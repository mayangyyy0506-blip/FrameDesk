#include "internal.hpp"
#include "media.h"
#include <d3d11.h>
#include <dxgi1_2.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <icodecapi.h>
#include <codecapi.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>

namespace stream {
namespace {

struct ViewerMF {
    Apartment apartment;
    ViewerMF() { check(MFStartup(MF_VERSION), "Media Foundation startup"); }
    ~ViewerMF() { MFShutdown(); }
};

struct Viewer {
    ViewerMF mf;
    HWND hwnd{};
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    ComPtr<IDXGISwapChain> swapChain;
    ComPtr<ID3D11VideoDevice> video;
    ComPtr<ID3D11VideoContext> vctx;
    ComPtr<ID3D11VideoProcessorEnumerator> vpEnum;
    ComPtr<ID3D11VideoProcessor> vp;
    ComPtr<ID3D11Texture2D> nv12Tex;
    ComPtr<ID3D11VideoProcessorInputView> inView;
    ComPtr<IMFTransform> decoder;
    ComPtr<IMFActivate> activation;
    ComPtr<IMFSample> reusableInSample;
    ComPtr<IMFMediaBuffer> reusableInBuf;
    DWORD reusableInCap{};
    ComPtr<IMFSample> reusableOutSample;
    ComPtr<IMFMediaBuffer> reusableOutBuf;
    DWORD reusableOutCap{};
    MFT_OUTPUT_STREAM_INFO cachedOutInfo{};
    bool hasOutInfo{};

    UINT canvasW{}, canvasH{};
    UINT codedW{}, codedH{};
    UINT visX{}, visY{}, visW{}, visH{};
    UINT stride{};
    bool running{};
    char error[192]{};

    ~Viewer() {
        if (decoder && running) {
            decoder->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
            decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        }
        if (activation) activation->ShutdownObject();
    }

    void initD3D(HWND target) {
        hwnd = target;
        RECT r{};
        GetClientRect(hwnd, &r);
        canvasW = std::max<UINT>(16, UINT(r.right - r.left));
        canvasH = std::max<UINT>(16, UINT(r.bottom - r.top));

        DXGI_SWAP_CHAIN_DESC scd{};
        scd.BufferCount = 2;
        scd.BufferDesc.Width = canvasW;
        scd.BufferDesc.Height = canvasH;
        scd.BufferDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        scd.OutputWindow = hwnd;
        scd.SampleDesc.Count = 1;
        scd.Windowed = TRUE;
        // Prefer modern flip-model swapchain + 1-frame max latency (-16..33ms DWM compositor lag),
        // with automatic fallback to classic discard swapchain on legacy drivers.
        scd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;

        UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;
        HRESULT hr = D3D11CreateDeviceAndSwapChain(
            nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
            nullptr, 0, D3D11_SDK_VERSION, &scd, &swapChain, &device, nullptr, &context);
        if (FAILED(hr)) {
            scd.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
            hr = D3D11CreateDeviceAndSwapChain(
                nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
                nullptr, 0, D3D11_SDK_VERSION, &scd, &swapChain, &device, nullptr, &context);
        }
        if (FAILED(hr)) {
            scd.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
            check(D3D11CreateDeviceAndSwapChain(
                nullptr, D3D_DRIVER_TYPE_WARP, nullptr, flags,
                nullptr, 0, D3D11_SDK_VERSION, &scd, &swapChain, &device, nullptr, &context), "D3D11 viewer device");
        }
        ComPtr<IDXGIDevice1> dxgiDev;
        if (SUCCEEDED(device.As(&dxgiDev))) {
            dxgiDev->SetMaximumFrameLatency(1);
        }
        check(device.As(&video), "D3D11 video device");
        check(context.As(&vctx), "D3D11 video context");
    }

    void initDecoder() {
        MFT_REGISTER_TYPE_INFO inType{MFMediaType_Video, MFVideoFormat_H264};
        MFT_REGISTER_TYPE_INFO outType{MFMediaType_Video, MFVideoFormat_NV12};
        IMFActivate **items{};
        UINT32 count{};
        check(MFTEnumEx(MFT_CATEGORY_VIDEO_DECODER, MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
                        &inType, &outType, &items, &count), "Enum H.264 decoders");
        if (count == 0) {
            CoTaskMemFree(items);
            throw Failure("No H.264 decoder available");
        }
        activation.Attach(items[0]);
        for (UINT32 i = 1; i < count; ++i) items[i]->Release();
        CoTaskMemFree(items);

        check(activation->ActivateObject(IID_PPV_ARGS(&decoder)), "Activate H.264 decoder");
        ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(decoder->GetAttributes(&attrs))) {
            attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
        }
        // Enable true 0-frame DPB reorder delay on Microsoft's H.264 MFT (msmpeg2vdec.dll) via ICodecAPI.
        ComPtr<ICodecAPI> api;
        if (SUCCEEDED(decoder.As(&api))) {
            VARIANT lowLat{};
            lowLat.vt = VT_BOOL;
            lowLat.boolVal = VARIANT_TRUE;
            api->SetValue(&CODECAPI_AVLowLatencyMode, &lowLat);
        }
        ComPtr<IMFMediaType> inMT;
        check(MFCreateMediaType(&inMT), "Decoder input type");
        check(inMT->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video), "Input major");
        check(inMT->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264), "Input subtype");
        check(decoder->SetInputType(0, inMT.Get(), 0), "Set H.264 input");

        configureOutputType();
        check(decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0), "Begin decoding");
        check(decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0), "Start decoding");
        running = true;
    }

    void configureOutputType() {
        for (DWORD idx = 0; ; ++idx) {
            ComPtr<IMFMediaType> candidate;
            HRESULT hr = decoder->GetOutputAvailableType(0, idx, &candidate);
            if (hr == MF_E_NO_MORE_TYPES) break;
            check(hr, "List decoder outputs");
            GUID sub{};
            if (SUCCEEDED(candidate->GetGUID(MF_MT_SUBTYPE, &sub)) && sub == MFVideoFormat_NV12) {
                check(decoder->SetOutputType(0, candidate.Get(), 0), "Set NV12 output");
                hasOutInfo = false;
                UINT32 w{}, h{};
                if (SUCCEEDED(MFGetAttributeSize(candidate.Get(), MF_MT_FRAME_SIZE, &w, &h)) && w >= 64 && h >= 64) {
                    UINT32 st = w;
                    if (SUCCEEDED(candidate->GetUINT32(MF_MT_DEFAULT_STRIDE, &st))) {
                        int32_t signedSt = static_cast<int32_t>(st);
                        st = UINT32(signedSt < 0 ? -signedSt : signedSt);
                    }
                    if (st < w) st = w;

                    // Honor H.264 crop aperture (e.g., 1920x1080 inside 1920x1088 macroblocks)
                    // so output never stretches vertically or reveals bottom green padding.
                    UINT ax = 0, ay = 0, aw = w, ah = h;
                    MFVideoArea area{};
                    UINT32 areaSize = 0;
                    if (SUCCEEDED(candidate->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE, reinterpret_cast<UINT8 *>(&area), sizeof(area), &areaSize)) &&
                        areaSize == sizeof(area) && area.Area.cx >= 64 && area.Area.cy >= 64) {
                        ax = UINT(std::max<INT16>(0, area.OffsetX.value));
                        ay = UINT(std::max<INT16>(0, area.OffsetY.value));
                        aw = std::min<UINT>(w - ax, UINT(area.Area.cx));
                        ah = std::min<UINT>(h - ay, UINT(area.Area.cy));
                    } else if (SUCCEEDED(candidate->GetBlob(MF_MT_GEOMETRIC_APERTURE, reinterpret_cast<UINT8 *>(&area), sizeof(area), &areaSize)) &&
                               areaSize == sizeof(area) && area.Area.cx >= 64 && area.Area.cy >= 64) {
                        ax = UINT(std::max<INT16>(0, area.OffsetX.value));
                        ay = UINT(std::max<INT16>(0, area.OffsetY.value));
                        aw = std::min<UINT>(w - ax, UINT(area.Area.cx));
                        ah = std::min<UINT>(h - ay, UINT(area.Area.cy));
                    }
                    ensureProcessor(w, h, ax, ay, aw, ah, st);
                }
                return;
            }
        }
        throw Failure("H.264 decoder does not expose NV12 output");
    }

    void ensureProcessor(UINT w, UINT h, UINT ax, UINT ay, UINT aw, UINT ah, UINT rowStride) {
        if (w == codedW && h == codedH && aw == visW && ah == visH && nv12Tex && vp) {
            visX = ax;
            visY = ay;
            stride = rowStride;
            return;
        }
        codedW = w;
        codedH = h;
        visX = ax;
        visY = ay;
        visW = aw;
        visH = ah;
        stride = rowStride;
        nv12Tex.Reset();
        inView.Reset();
        vp.Reset();
        vpEnum.Reset();

        D3D11_TEXTURE2D_DESC td{};
        td.Width = w;
        td.Height = h;
        td.MipLevels = 1;
        td.ArraySize = 1;
        td.Format = DXGI_FORMAT_NV12;
        td.SampleDesc.Count = 1;
        td.Usage = D3D11_USAGE_DEFAULT;
        check(device->CreateTexture2D(&td, nullptr, &nv12Tex), "NV12 upload texture");

        D3D11_VIDEO_PROCESSOR_CONTENT_DESC desc{};
        desc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
        desc.InputWidth = w;
        desc.InputHeight = h;
        desc.OutputWidth = std::max<UINT>(16, canvasW);
        desc.OutputHeight = std::max<UINT>(16, canvasH);
        desc.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
        check(video->CreateVideoProcessorEnumerator(&desc, &vpEnum), "Viewer VP enum");
        check(video->CreateVideoProcessor(vpEnum.Get(), 0, &vp), "Viewer VP");
        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC iv{};
        iv.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        check(video->CreateVideoProcessorInputView(nv12Tex.Get(), vpEnum.Get(), &iv, &inView), "Viewer VP input");

        // Disable automatic sharpening/denoising filters that soften crisp desktop text.
        vctx->VideoProcessorSetStreamAutoProcessingMode(vp.Get(), 0, FALSE);
        D3D11_VIDEO_PROCESSOR_COLOR_SPACE inCS{}, outCS{};
        inCS.Nominal_Range = 1;  // video range NV12
        inCS.YCbCr_Matrix = 1;   // BT.709
        outCS.Nominal_Range = 2; // full range RGB
        outCS.YCbCr_Matrix = 1;
        vctx->VideoProcessorSetStreamColorSpace(vp.Get(), 0, &inCS);
        vctx->VideoProcessorSetOutputColorSpace(vp.Get(), &outCS);
    }

    void resize(int w, int h) {
        UINT nw = std::max<UINT>(16, UINT(w));
        UINT nh = std::max<UINT>(16, UINT(h));
        if (nw == canvasW && nh == canvasH) return;
        canvasW = nw;
        canvasH = nh;
        context->OMSetRenderTargets(0, nullptr, nullptr);
        context->Flush();
        swapChain->ResizeBuffers(0, canvasW, canvasH, DXGI_FORMAT_B8G8R8A8_UNORM, 0);
        if (codedW > 0 && codedH > 0) {
            UINT cw = codedW, ch = codedH, ax = visX, ay = visY, aw = visW, ah = visH, st = stride;
            codedW = 0; // force VP recreate for new output size
            ensureProcessor(cw, ch, ax, ay, aw, ah, st);
        }
    }

    bool presentNV12(const BYTE *data, DWORD len, bool fillMode) {
        if (!nv12Tex || !vp || codedW == 0 || codedH == 0 || visW == 0 || visH == 0) return false;
        const UINT need = stride * (codedH + codedH / 2);
        if (len < need) return false;
        context->UpdateSubresource(nv12Tex.Get(), 0, nullptr, data, stride, 0);

        ComPtr<ID3D11Texture2D> back;
        check(swapChain->GetBuffer(0, IID_PPV_ARGS(&back)), "SwapChain backbuffer");
        D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ov{};
        ov.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
        ComPtr<ID3D11VideoProcessorOutputView> outView;
        check(video->CreateVideoProcessorOutputView(back.Get(), vpEnum.Get(), &ov, &outView), "Viewer VP output");

        D3D11_VIDEO_COLOR bg{};
        bg.RGBA = {0.f, 0.f, 0.f, 1.f};
        vctx->VideoProcessorSetOutputBackgroundColor(vp.Get(), FALSE, &bg);

        double sx = double(canvasW) / double(visW);
        double sy = double(canvasH) / double(visH);
        RECT srcRect{LONG(visX), LONG(visY), LONG(visX + visW), LONG(visY + visH)};
        RECT dstRect{0, 0, LONG(canvasW), LONG(canvasH)};
        if (fillMode) {
            double scale = std::max(sx, sy);
            double cropW = double(canvasW) / scale;
            double cropH = double(canvasH) / scale;
            LONG cx = LONG(visX) + LONG(std::round((double(visW) - cropW) * 0.5));
            LONG cy = LONG(visY) + LONG(std::round((double(visH) - cropH) * 0.5));
            srcRect = {std::max<LONG>(LONG(visX), cx), std::max<LONG>(LONG(visY), cy),
                       std::min<LONG>(LONG(visX + visW), cx + LONG(std::round(cropW))),
                       std::min<LONG>(LONG(visY + visH), cy + LONG(std::round(cropH)))};
        } else {
            // Crisp aspect-fit: zero stretching, zero cropping!
            double scale = std::min(sx, sy);
            LONG dw = LONG(std::round(double(visW) * scale));
            LONG dh = LONG(std::round(double(visH) * scale));
            LONG ox = (LONG(canvasW) - dw) / 2;
            LONG oy = (LONG(canvasH) - dh) / 2;
            dstRect = {ox, oy, ox + dw, oy + dh};
        }
        RECT fullTarget{0, 0, LONG(canvasW), LONG(canvasH)};
        vctx->VideoProcessorSetStreamSourceRect(vp.Get(), 0, TRUE, &srcRect);
        vctx->VideoProcessorSetStreamDestRect(vp.Get(), 0, TRUE, &dstRect);
        vctx->VideoProcessorSetOutputTargetRect(vp.Get(), TRUE, &fullTarget);
        D3D11_VIDEO_PROCESSOR_STREAM st{};
        st.Enable = TRUE;
        st.pInputSurface = inView.Get();
        check(vctx->VideoProcessorBlt(vp.Get(), outView.Get(), 0, 1, &st), "Viewer VP blit");
        check(swapChain->Present(0, 0), "Present decoded desktop");
        return true;
    }

    int decode(const BYTE *annexB, int length, bool fillMode, int *outW, int *outH) {
        const DWORD inLen = DWORD(length);
        if (!reusableInSample || !reusableInBuf || reusableInCap < inLen) {
            reusableInSample.Reset();
            reusableInBuf.Reset();
            const DWORD cap = std::max<DWORD>(inLen * 2, 256 * 1024);
            check(MFCreateSample(&reusableInSample), "Create input sample");
            check(MFCreateMemoryBuffer(cap, &reusableInBuf), "Create input buffer");
            check(reusableInSample->AddBuffer(reusableInBuf.Get()), "Add input buffer");
            reusableInCap = cap;
        }
        BYTE *dst{};
        check(reusableInBuf->Lock(&dst, nullptr, nullptr), "Lock input buffer");
        std::memcpy(dst, annexB, size_t(inLen));
        reusableInBuf->Unlock();
        check(reusableInBuf->SetCurrentLength(inLen), "Set input length");

        HRESULT hr = decoder->ProcessInput(0, reusableInSample.Get(), 0);
        // An output backlog can refuse new input. Drain it and retry this
        // same access unit instead of silently losing a keyframe.
        bool retryInput = hr == MF_E_NOTACCEPTING;
        if (!retryInput) check(hr, "Decoder ProcessInput");

        int presented = 0;
        for (int tries = 0; tries < 16; ++tries) {
            if (!hasOutInfo) {
                check(decoder->GetOutputStreamInfo(0, &cachedOutInfo), "Decoder output info");
                hasOutInfo = true;
            }
            const auto &info = cachedOutInfo;
            MFT_OUTPUT_DATA_BUFFER out{};
            ComPtr<IMFSample> outSample;
            if (!(info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES))) {
                const DWORD need = std::max<DWORD>(info.cbSize, std::max<DWORD>(stride * (codedH + codedH / 2), 1920 * 1088 * 3 / 2));
                if (!reusableOutSample || !reusableOutBuf || reusableOutCap < need) {
                    reusableOutSample.Reset();
                    reusableOutBuf.Reset();
                    check(MFCreateSample(&reusableOutSample), "Create output sample");
                    check(MFCreateMemoryBuffer(need, &reusableOutBuf), "Create output buffer");
                    check(reusableOutSample->AddBuffer(reusableOutBuf.Get()), "Add output buffer");
                    reusableOutCap = need;
                }
                reusableOutBuf->SetCurrentLength(0);
                outSample = reusableOutSample;
                out.pSample = outSample.Get();
            }
            DWORD status{};
            hr = decoder->ProcessOutput(0, 1, &out, &status);
            if (out.pEvents) out.pEvents->Release();
            if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
                if (!retryInput) break;
                check(decoder->ProcessInput(0, reusableInSample.Get(), 0), "Retry decoder input");
                retryInput = false;
                continue;
            }
            if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
                configureOutputType();
                continue;
            }
            check(hr, "Decoder ProcessOutput");
            if (out.pSample && out.pSample != outSample.Get()) outSample.Attach(out.pSample);
            if (!outSample) break;

            ComPtr<IMFMediaBuffer> contig;
            check(outSample->ConvertToContiguousBuffer(&contig), "Decoder contiguous buffer");
            BYTE *pixels{};
            DWORD pLen{};
            check(contig->Lock(&pixels, nullptr, &pLen), "Lock NV12 pixels");
            try {
                if (presentNV12(pixels, pLen, fillMode)) presented++;
            } catch (...) {
                contig->Unlock();
                throw;
            }
            contig->Unlock();
        }
        if (outW) *outW = int(visW);
        if (outH) *outH = int(visH);
        return presented;
    }
};

} // namespace
} // namespace stream

extern "C" void *viewer_open(unsigned long long hwnd, char *error, int cap) {
    try {
        auto v = std::make_unique<stream::Viewer>();
        v->initD3D(reinterpret_cast<HWND>(static_cast<uintptr_t>(hwnd)));
        v->initDecoder();
        return v.release();
    } catch (const stream::Failure &e) { stream::report(error, cap, e.message); }
    catch (...) { stream::report(error, cap, "Viewer initialization failed"); }
    return nullptr;
}

extern "C" void viewer_resize(void *handle, int width, int height) {
    if (!handle) return;
    try { static_cast<stream::Viewer *>(handle)->resize(width, height); }
    catch (...) {}
}

extern "C" int viewer_decode(void *handle, const unsigned char *annexB, int length, int fillMode, int *outWidth, int *outHeight) {
    auto *v = static_cast<stream::Viewer *>(handle);
    if (!v || !annexB || length <= 0) return -1;
    try { return v->decode(annexB, length, fillMode != 0, outWidth, outHeight); }
    catch (const stream::Failure &e) { stream::report(v->error, sizeof(v->error), e.message); }
    catch (...) { stream::report(v->error, sizeof(v->error), "Decode frame failed"); }
    return -1;
}

extern "C" const char *viewer_error(void *handle) {
    return handle ? static_cast<stream::Viewer *>(handle)->error : "";
}

extern "C" void viewer_close(void *handle) {
    delete static_cast<stream::Viewer *>(handle);
}
