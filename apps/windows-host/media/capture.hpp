#pragma once

#include "internal.hpp"
#include "software_capture.hpp"
#include <array>
#include <d3d11.h>
#include <d3d10.h>
#include <dxgi1_2.h>
#include <mfapi.h>
#include <mfidl.h>

namespace stream {
// All methods run on the capture thread. The encoder may access D3D11 through
// its own device manager, hence device multithreading protection.
struct Capture {
    std::unique_ptr<SoftwareCapture> software;
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    ComPtr<IDXGIOutputDuplication> duplication;
    ComPtr<ID3D11Texture2D> raw, desktop, staging;
    ComPtr<ID3D11VideoDevice> video;
    ComPtr<ID3D11VideoContext> processorContext;
    ComPtr<ID3D11VideoProcessorEnumerator> enumerator;
    ComPtr<ID3D11VideoProcessor> processor;
    ComPtr<ID3D11VideoProcessorInputView> inputView;
    D3D11_TEXTURE2D_DESC output{};
    UINT width{}, height{};
    bool hasImage{}, separateCursor{}, gdi{}, lastDrawCursor{true}, rawValid{};
    LUID adapterID{};
    struct NV12Slot {
        ComPtr<ID3D11Texture2D> tex;
        ComPtr<ID3D11VideoProcessorOutputView> view;
        ULONG idleRefs{};
    };
    std::array<NV12Slot, 8> nv12Pool{};
    size_t poolCursor{};
    ComPtr<ID3D11Texture2D> swNv12;
    ComPtr<ID3D11VideoProcessorOutputView> swView;

    void initialize(int maxWidth, int maxHeight, UINT fps) {
        ComPtr<IDXGIFactory1> factory;
        check(CreateDXGIFactory1(IID_PPV_ARGS(&factory)), "DXGI factory");
        const HMONITOR primary = MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
        ComPtr<IDXGIOutput1> selected;
        for (UINT a = 0; !selected; ++a) {
            ComPtr<IDXGIAdapter1> adapter;
            check(factory->EnumAdapters1(a, &adapter), "Find adapter for primary monitor");
            for (UINT i = 0; ; ++i) {
                ComPtr<IDXGIOutput> candidate;
                const auto hr = adapter->EnumOutputs(i, &candidate);
                if (hr == DXGI_ERROR_NOT_FOUND) break;
                check(hr, "List display outputs");
                DXGI_OUTPUT_DESC desc{};
                if (FAILED(candidate->GetDesc(&desc)) || !desc.AttachedToDesktop || desc.Monitor != primary) continue;
                if (desc.Rotation != DXGI_MODE_ROTATION_IDENTITY)
                    throw Failure("Use a non-rotated primary display");
                check(candidate.As(&selected), "Primary monitor");
                DXGI_ADAPTER_DESC1 gpu{};
                check(adapter->GetDesc1(&gpu), "Display adapter");
                adapterID = gpu.AdapterLuid;
                check(D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
                                        D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                                        nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, &context), "D3D11 device");
                break;
            }
        }
        ComPtr<ID3D10Multithread> threading;
        check(device.As(&threading), "D3D11 thread protection");
        threading->SetMultithreadProtected(TRUE);
        check(selected->DuplicateOutput(device.Get(), &duplication), "DXGI desktop duplication");
        DXGI_OUTDUPL_DESC mode{};
        duplication->GetDesc(&mode);
        const UINT w = mode.ModeDesc.Width, h = mode.ModeDesc.Height;
        if (!w || !h || mode.ModeDesc.Format != DXGI_FORMAT_B8G8R8A8_UNORM)
            throw Failure("Expected a BGRA desktop");
        double scale = std::min({1., double(maxWidth) / w, double(maxHeight) / h});
        width = UINT(w * scale + 1e-6) & ~1u;
        height = UINT(h * scale + 1e-6) & ~1u;
        if (width < 64 || height < 64) throw Failure("Video extent too small");

        D3D11_TEXTURE2D_DESC src{};
        src.Width = w;
        src.Height = h;
        src.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        src.MipLevels = src.ArraySize = src.SampleDesc.Count = 1;
        src.BindFlags = D3D11_BIND_RENDER_TARGET;
        check(device->CreateTexture2D(&src, nullptr, &raw), "Raw desktop texture");
        src.MiscFlags = D3D11_RESOURCE_MISC_GDI_COMPATIBLE;
        gdi = SUCCEEDED(device->CreateTexture2D(&src, nullptr, &desktop));
        if (!gdi) {
            src.MiscFlags = 0;
            check(device->CreateTexture2D(&src, nullptr, &desktop), "Desktop texture");
        }
        output = src;
        output.Width = width;
        output.Height = height;
        output.Format = DXGI_FORMAT_NV12;
        output.MiscFlags = 0;

        check(device.As(&video), "D3D11 video conversion");
        check(context.As(&processorContext), "D3D11 video context");
        D3D11_VIDEO_PROCESSOR_CONTENT_DESC content{};
        content.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
        content.InputWidth = w;
        content.InputHeight = h;
        content.OutputWidth = width;
        content.OutputHeight = height;
        content.InputFrameRate = content.OutputFrameRate = {fps, 1};
        content.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
        check(video->CreateVideoProcessorEnumerator(&content, &enumerator), "Video processor enumeration");
        check(video->CreateVideoProcessor(enumerator.Get(), 0, &processor), "Video processor");
        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC iv{};
        iv.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        check(video->CreateVideoProcessorInputView(desktop.Get(), enumerator.Get(), &iv, &inputView),
              "Video processor BGRA input");
        RECT source{0, 0, LONG(w), LONG(h)}, target{0, 0, LONG(width), LONG(height)};
        processorContext->VideoProcessorSetStreamSourceRect(processor.Get(), 0, TRUE, &source);
        processorContext->VideoProcessorSetStreamDestRect(processor.Get(), 0, TRUE, &target);
        processorContext->VideoProcessorSetOutputTargetRect(processor.Get(), TRUE, &target);
        processorContext->VideoProcessorSetStreamFrameFormat(processor.Get(), 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
        processorContext->VideoProcessorSetStreamAutoProcessingMode(processor.Get(), 0, FALSE);
        D3D11_VIDEO_PROCESSOR_COLOR_SPACE inputColor{}, outputColor{};
        inputColor.Nominal_Range = 2; // RGB full range
        inputColor.YCbCr_Matrix = outputColor.YCbCr_Matrix = 1; // BT.709
        outputColor.Nominal_Range = 1; // NV12 video range
        processorContext->VideoProcessorSetStreamColorSpace(processor.Get(), 0, &inputColor);
        processorContext->VideoProcessorSetOutputColorSpace(processor.Get(), &outputColor);
    }

    void cursor() {
        CURSORINFO c{};
        c.cbSize = sizeof(c);
        if (!GetCursorInfo(&c) || !(c.flags & CURSOR_SHOWING) || !c.hCursor) return;
        ICONINFO icon{};
        if (!GetIconInfo(c.hCursor, &icon)) return;
        const int x = c.ptScreenPos.x - int(icon.xHotspot);
        const int y = c.ptScreenPos.y - int(icon.yHotspot);
        if (icon.hbmColor) DeleteObject(icon.hbmColor);
        if (icon.hbmMask) DeleteObject(icon.hbmMask);
        ComPtr<IDXGISurface1> surface;
        HDC dc = nullptr;
        if (FAILED(desktop.As(&surface)) || FAILED(surface->GetDC(FALSE, &dc))) return;
        DrawIconEx(dc, x, y, c.hCursor, 0, 0, 0, nullptr, DI_NORMAL);
        check(surface->ReleaseDC(nullptr), "Release cursor drawing surface");
    }

    bool update(bool repeat, bool drawCursor, UINT waitMs = 4) {
        if (software) {
            software->update(drawCursor);
            hasImage = true;
            return true;
        }
        DXGI_OUTDUPL_FRAME_INFO info{};
        ComPtr<IDXGIResource> resource;
        HRESULT hr = duplication->AcquireNextFrame(waitMs, &info, &resource);
        if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
            if (!hasImage) return false;
            if (drawCursor != lastDrawCursor) {
                if (!rawValid && !lastDrawCursor) {
                    context->CopyResource(raw.Get(), desktop.Get());
                    rawValid = true;
                }
                if (rawValid) context->CopyResource(desktop.Get(), raw.Get());
                if (drawCursor && separateCursor && gdi) cursor();
                lastDrawCursor = drawCursor;
                return true;
            }
            return repeat;
        }
        check(hr, "Desktop changed or disconnected");
        ComPtr<ID3D11Texture2D> frame;
        hr = resource.As(&frame);
        const bool needOverlay = drawCursor && separateCursor && gdi;
        if (SUCCEEDED(hr)) {
            if (needOverlay) {
                context->CopyResource(raw.Get(), frame.Get());
                rawValid = true;
            } else {
                // Fast zero-redundant-copy path when host hardware cursor is hidden!
                context->CopyResource(desktop.Get(), frame.Get());
                rawValid = false;
            }
        }
        check(duplication->ReleaseFrame(), "Release desktop frame");
        check(hr, "Desktop texture access");
        if (info.LastMouseUpdateTime.QuadPart)
            separateCursor = info.PointerPosition.Visible != FALSE;
        if (needOverlay) {
            context->CopyResource(desktop.Get(), raw.Get());
            if (drawCursor && separateCursor && gdi) cursor();
        } else if (drawCursor && separateCursor && gdi) {
            context->CopyResource(raw.Get(), desktop.Get());
            rawValid = true;
            cursor();
        }
        lastDrawCursor = drawCursor;
        hasImage = true;
        return true;
    }

    ComPtr<IMFMediaBuffer> convert(bool gpuInput) {
        if (software) return software->convert();
        // Reuse pre-allocated NV12 GPU surfaces once released by the async MFT
        // (eliminating 60-120/sec kernel WDDM CreateTexture2D page-table stalls).
        ComPtr<ID3D11Texture2D> nv12;
        ComPtr<ID3D11VideoProcessorOutputView> view;
        if (gpuInput) {
            for (size_t k = 0; k < nv12Pool.size(); ++k) {
                const size_t idx = (poolCursor + k) % nv12Pool.size();
                auto &slot = nv12Pool[idx];
                if (!slot.tex) {
                    check(device->CreateTexture2D(&output, nullptr, &slot.tex), "NV12 texture");
                    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ov{};
                    ov.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
                    check(video->CreateVideoProcessorOutputView(slot.tex.Get(), enumerator.Get(), &ov, &slot.view),
                          "Video processor NV12 output");
                    slot.tex->AddRef();
                    slot.idleRefs = slot.tex->Release();
                    nv12 = slot.tex;
                    view = slot.view;
                    poolCursor = (idx + 1) % nv12Pool.size();
                    break;
                }
                slot.tex->AddRef();
                const ULONG refs = slot.tex->Release();
                if (refs <= slot.idleRefs) {
                    nv12 = slot.tex;
                    view = slot.view;
                    poolCursor = (idx + 1) % nv12Pool.size();
                    break;
                }
            }
        } else {
            if (!swNv12) {
                check(device->CreateTexture2D(&output, nullptr, &swNv12), "NV12 texture");
                D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ov{};
                ov.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
                check(video->CreateVideoProcessorOutputView(swNv12.Get(), enumerator.Get(), &ov, &swView),
                      "Video processor NV12 output");
            }
            nv12 = swNv12;
            view = swView;
        }
        if (!nv12) {
            check(device->CreateTexture2D(&output, nullptr, &nv12), "NV12 texture");
            D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ov{};
            ov.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
            check(video->CreateVideoProcessorOutputView(nv12.Get(), enumerator.Get(), &ov, &view),
                  "Video processor NV12 output");
        }
        D3D11_VIDEO_PROCESSOR_STREAM stream{};
        stream.Enable = TRUE;
        stream.pInputSurface = inputView.Get();
        check(processorContext->VideoProcessorBlt(processor.Get(), view.Get(), 0, 1, &stream),
              "Scale and convert desktop");
        ComPtr<IMFMediaBuffer> buffer;
        if (gpuInput) {
            check(MFCreateDXGISurfaceBuffer(__uuidof(ID3D11Texture2D), nv12.Get(), 0, FALSE, &buffer),
                  "GPU encoder surface");
            ComPtr<IMF2DBuffer> planar;
            DWORD length{};
            check(buffer.As(&planar), "DXGI plane layout");
            check(planar->GetContiguousLength(&length), "NV12 length");
            check(buffer->SetCurrentLength(length), "DXGI buffer size");
            context->Flush();
        } else {
            if (!staging) {
                auto desc = output;
                desc.BindFlags = 0;
                desc.Usage = D3D11_USAGE_STAGING;
                desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
                check(device->CreateTexture2D(&desc, nullptr, &staging), "Software encoder staging");
            }
            const DWORD length = width * (height + height / 2);
            check(MFCreateMemoryBuffer(length, &buffer), "Software input buffer");
            context->CopyResource(staging.Get(), nv12.Get());
            D3D11_MAPPED_SUBRESOURCE map{};
            check(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &map), "NV12 readback");
            BYTE *dst = nullptr;
            HRESULT hr = buffer->Lock(&dst, nullptr, nullptr);
            if (SUCCEEDED(hr)) {
                auto src = static_cast<const BYTE *>(map.pData);
                for (UINT y = 0; y < height + height/2; ++y)
                    std::memcpy(dst + y*width, src + size_t(y)*map.RowPitch, width);
                hr = buffer->Unlock();
            }
            context->Unmap(staging.Get(), 0);
            check(hr, "CPU encoder input");
            check(buffer->SetCurrentLength(length), "Software buffer size");
        }
        return buffer;
    }
};
} // namespace stream
