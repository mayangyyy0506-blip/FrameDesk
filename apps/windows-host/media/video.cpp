#include "media.h"
#include "capture.hpp"
#include "annexb.hpp"
#include <mftransform.h>
#include <mferror.h>
#include <icodecapi.h>
#include <codecapi.h>
#include <mmsystem.h>
#include <chrono>
#include <deque>
#include <thread>

namespace stream {
namespace {
using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;

struct TimerResolution {
    TimerResolution() { timeBeginPeriod(1); }
    ~TimerResolution() { timeEndPeriod(1); }
};

struct Foundation {
    Apartment apartment;
    TimerResolution timerRes;
    Foundation() { check(MFStartup(MF_VERSION), "Media Foundation startup"); }
    ~Foundation() { MFShutdown(); }
};

struct Candidates {
    IMFActivate **items{};
    UINT32 count{};
    ~Candidates() {
        for (UINT32 i = 0; i < count; ++i) items[i]->Release();
        CoTaskMemFree(items);
    }
    void enumerate(bool hardware) {
        MFT_REGISTER_TYPE_INFO in{MFMediaType_Video, MFVideoFormat_NV12};
        MFT_REGISTER_TYPE_INFO out{MFMediaType_Video, MFVideoFormat_H264};
        const UINT32 flags = MFT_ENUM_FLAG_SORTANDFILTER |
            (hardware ? MFT_ENUM_FLAG_HARDWARE : MFT_ENUM_FLAG_SYNCMFT);
        check(MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, flags, &in, &out, &items, &count), "List H.264 encoders");
    }
};

struct Encoder {
    ComPtr<IMFActivate> activation;
    ComPtr<IMFTransform> codec;
    ComPtr<ICodecAPI> tuning;
    ComPtr<IMFMediaEventGenerator> events;
    ComPtr<IMFDXGIDeviceManager> manager;
    ComPtr<IMFSample> syncOutSample;
    ComPtr<IMFMediaBuffer> syncOutBuffer;
    DWORD syncOutCap{};
    MFT_OUTPUT_STREAM_INFO output{};
    H264 stream;
    bool gpu{}, running{};
    int inputs{}, outputs{};
    bool syncPending{};
    LONGLONG tick{};
    struct Timing {
        LONGLONG pts;
        Clock::time_point submit;
        double setup;
    };
    std::deque<Timing> pending;
    double lastPrepare=-1, lastEncode=-1;
    Clock::time_point origin = Clock::now();

    ~Encoder() {
        if (running) {
            codec->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
            codec->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        }
        if (activation) activation->ShutdownObject();
    }

    void set(const GUID &id, UINT32 value, bool boolean=false) {
        if (!tuning) return;
        VARIANT setting{};
        if (boolean) {
            setting.vt = VT_BOOL;
            setting.boolVal = value ? VARIANT_TRUE : VARIANT_FALSE;
        } else {
            setting.vt = VT_UI4;
            setting.ulVal = value;
        }
        // Codec knobs are optional and vary by driver.
        tuning->SetValue(&id, &setting);
    }

    void headers() {
        ComPtr<IMFMediaType> format;
        check(codec->GetOutputCurrentType(0, &format), "Encoder output type");
        UINT32 size{};
        if (SUCCEEDED(format->GetBlobSize(MF_MT_MPEG_SEQUENCE_HEADER, &size)) && size && size < 65536) {
            H264::Bytes bytes(size);
            if (SUCCEEDED(format->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER, bytes.data(), size, &size)))
                stream.config(bytes.data(), size);
        }
        check(codec->GetOutputStreamInfo(0, &output), "Encoder stream info");
    }

    void setup(IMFActivate *a, Capture &cap, int fps, int kbps, bool hardware) {
        gpu = hardware;
        activation = a;
        check(a->ActivateObject(IID_PPV_ARGS(&codec)), "Activate H.264 encoder");
        ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(codec->GetAttributes(&attrs))) {
            if (MFGetAttributeUINT32(attrs.Get(), MF_TRANSFORM_ASYNC, 0)) {
                check(attrs->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE), "Enable async encoder");
                check(codec.As(&events), "Async encoder events");
            }
            attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
        }
        if (gpu) {
            UINT token{};
            check(MFCreateDXGIDeviceManager(&token, &manager), "DXGI device manager");
            check(manager->ResetDevice(cap.device.Get(), token), "Attach capture device");
            check(codec->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER,
                  reinterpret_cast<ULONG_PTR>(manager.Get())), "Encoder device binding");
        }
        codec.As(&tuning);
        set(CODECAPI_AVLowLatencyMode, 1, true);
        set(CODECAPI_AVEncCommonRealTime, 1, true);
        set(CODECAPI_AVEncCommonLowLatency, 1, true);
        set(CODECAPI_AVEncCommonRateControlMode, eAVEncCommonRateControlMode_CBR);
        set(CODECAPI_AVEncMPVDefaultBPictureCount, 0);
        // Long GOP eliminates periodic 2-second keyframe spikes; PLI triggers instant IDR on packet loss.
        set(CODECAPI_AVEncMPVGOPSize, fps * 10);
        set(CODECAPI_AVEncCommonQualityVsSpeed, 30);
        set(CODECAPI_AVEncCommonMaxBitRate, UINT32(kbps) * 1250);
        // Tight 0.5s VBV buffer prevents bursty motion frames from queuing in UDP buffers during fast window drags.
        set(CODECAPI_AVEncCommonBufferSize, UINT32(kbps) * 500);
        auto format = [&](const GUID &subtype) {
            ComPtr<IMFMediaType> type;
            check(MFCreateMediaType(&type), "Create video format");
            check(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video), "Video type");
            check(type->SetGUID(MF_MT_SUBTYPE, subtype), "Video subtype");
            check(MFSetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, cap.width, cap.height), "Video size");
            check(MFSetAttributeRatio(type.Get(), MF_MT_FRAME_RATE, fps, 1), "Video rate");
            MFSetAttributeRatio(type.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
            type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
            type->SetUINT32(MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
            type->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
            type->SetUINT32(MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709);
            return type;
        };
        // Prefer Baseline, matching the negotiated 42e01f profile and mobile decoders.
        HRESULT outHR = E_FAIL;
        for (UINT32 prof : {UINT32(eAVEncH264VProfile_Base), UINT32(eAVEncH264VProfile_Main), UINT32(eAVEncH264VProfile_High)}) {
            auto out = format(MFVideoFormat_H264);
            out->SetUINT32(MF_MT_AVG_BITRATE, UINT32(kbps) * 1000);
            out->SetUINT32(MF_MT_MPEG2_PROFILE, prof);
            outHR = codec->SetOutputType(0, out.Get(), 0);
            if (SUCCEEDED(outHR)) break;
        }
        check(outHR, "H.264 output configuration");
        auto in = format(MFVideoFormat_NV12);
        in->SetUINT32(MF_MT_DEFAULT_STRIDE, cap.width);
        check(codec->SetInputType(0, in.Get(), 0), "NV12 input configuration");
        headers();
        tick = 10000000 / fps;
        check(codec->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0), "Begin encoding");
        running = true;
        check(codec->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0), "Start encoding");
        origin = Clock::now();
    }

    void poll() {
        if (!events) return;
        for (int i=0; i<32; ++i) {
            ComPtr<IMFMediaEvent> event;
            HRESULT hr = events->GetEvent(MF_EVENT_FLAG_NO_WAIT, &event);
            if (hr == MF_E_NO_EVENTS_AVAILABLE) break;
            check(hr, "Encoder event");
            MediaEventType type{};
            check(event->GetType(&type), "Event type");
            check(event->GetStatus(&hr), "Event status");
            check(hr, "Asynchronous encoder");
            if (type == METransformNeedInput) ++inputs;
            if (type == METransformHaveOutput) ++outputs;
        }
    }

    void feed(Capture &cap, bool key, Clock::time_point began) {
        ComPtr<IMFSample> sample;
        check(MFCreateSample(&sample), "Encoder input");
        auto data = cap.convert(gpu);
        check(sample->AddBuffer(data.Get()), "Encoder frame");
        auto submit=Clock::now();
        const auto elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(submit-origin);
        LONGLONG pts=elapsed.count()/100;
        check(sample->SetSampleTime(pts), "Input timestamp");
        sample->SetSampleDuration(tick);
        if (key) set(CODECAPI_AVEncVideoForceKeyFrame, 1);
        check(codec->ProcessInput(0, sample.Get(), 0), "Submit H.264 input");
        if (pending.size()>=128) pending.pop_front();
        pending.push_back({pts,submit,std::chrono::duration<double,std::milli>(submit-began).count()});
        if (events) --inputs;
        else syncPending = true;
    }

    int take(BYTE *dest, DWORD size) {
        if (events && !outputs) return 0;
        if (events) --outputs;
        MFT_OUTPUT_DATA_BUFFER result{};
        ComPtr<IMFSample> sample;
        if (!(output.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES)) {
            const DWORD need = std::max<DWORD>(output.cbSize, 1024 * 1024);
            if (!syncOutSample || !syncOutBuffer || syncOutCap < need) {
                syncOutSample.Reset();
                syncOutBuffer.Reset();
                check(MFCreateSample(&syncOutSample), "Encoder output");
                check(MFCreateAlignedMemoryBuffer(need,
                      output.cbAlignment ? output.cbAlignment - 1 : 0, &syncOutBuffer), "Output allocation");
                check(syncOutSample->AddBuffer(syncOutBuffer.Get()), "Prepare encoder output");
                syncOutCap = need;
            }
            syncOutBuffer->SetCurrentLength(0);
            sample = syncOutSample;
            result.pSample = sample.Get();
        }
        DWORD flags{};
        HRESULT hr = codec->ProcessOutput(0, 1, &result, &flags);
        if (result.pEvents) result.pEvents->Release();
        if (result.pSample && result.pSample != sample.Get()) sample.Attach(result.pSample);
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) { syncPending = false; return 0; }
        if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
            ComPtr<IMFMediaType> fmt;
            check(codec->GetOutputAvailableType(0, 0, &fmt), "Updated output");
            check(codec->SetOutputType(0, fmt.Get(), 0), "Accept updated stream");
            headers();
            if (events) ++outputs;
            return 0;
        }
        check(hr, "H.264 output");
        syncPending = !events && (result.dwStatus & MFT_OUTPUT_DATA_BUFFER_INCOMPLETE);
        if (!sample || (result.dwStatus & MFT_OUTPUT_DATA_BUFFER_NO_SAMPLE) == MFT_OUTPUT_DATA_BUFFER_NO_SAMPLE)
            return 0;
        // Match the input timestamp returned by the MFT. Do not infer frame
        // identity from output order or report synthetic zero latency.
        LONGLONG pts{};
        lastPrepare=lastEncode=-1;
        if (SUCCEEDED(sample->GetSampleTime(&pts))) {
            auto it=std::find_if(pending.begin(),pending.end(),[&](const Timing &t){return t.pts==pts;});
            if (it!=pending.end()) {
                lastPrepare=it->setup;
                lastEncode=std::chrono::duration<double,std::milli>(Clock::now()-it->submit).count();
                pending.erase(it);
            }
        }
        ComPtr<IMFMediaBuffer> buffer;
        check(sample->ConvertToContiguousBuffer(&buffer), "H.264 frame");
        if (stream.sps.empty()) headers();
        BYTE *src{};
        DWORD n{};
        check(buffer->Lock(&src, nullptr, &n), "H.264 bytes");
        int count = n ? stream.copy(src,n,dest,size) : 0;
        buffer->Unlock();
        if (count<0) throw Failure("Invalid or oversized H.264 frame");
        return count;
    }
};

struct Video {
    Foundation mf;
    Capture capture;
    std::unique_ptr<Encoder> encoder;
    int fps{}, kbps{};
    bool force{true};
    Clock::time_point next{}, submitted{}, produced{};
    char info[160]{}, error[192]{};

    void useSoftware(int maxWidth, int maxHeight) {
        encoder.reset();
        capture = Capture{};
        capture.software = std::make_unique<SoftwareCapture>();
        capture.software->open(maxWidth, maxHeight);
        capture.width = capture.software->width;
        capture.height = capture.software->height;
        fps = std::min(fps, 30);
        kbps = std::min(kbps, 6000);
        if (!choose(false)) throw Failure(error[0] ? error : "No software H.264 encoder");
    }

    bool choose(bool hardware) {
        Candidates list;
        try { list.enumerate(hardware); }
        catch (const Failure &e) { if (!hardware) throw; return false; }
        for (UINT32 i=0; i<list.count; ++i) {
            try {
                auto candidate = std::make_unique<Encoder>();
                candidate->setup(list.items[i], capture, fps, kbps, hardware);
                encoder = std::move(candidate);
                std::snprintf(info, sizeof(info), "%ux%u / %d fps / %s / H.264 %s",
                              capture.width, capture.height, fps, capture.software ? "GDI" : "DXGI", hardware?"HW MFT":"SW MFT");
                next = produced = Clock::now();
                submitted = {};
                force = true;
                return true;
            } catch (const Failure &e) { report(error,sizeof(error),e.message); }
        }
        return false;
    }

    bool delivered = false;
    bool pendingNudge = false;
    int read(BYTE *dst, int capacity, bool key, bool drawCursor, bool nudge) {
        force |= key;
        pendingNudge |= nudge;
        auto &enc = *encoder;
        enc.poll();
        if (enc.outputs || enc.syncPending) {
            int n=enc.take(dst,capacity);
            if (n) { delivered=true; produced=Clock::now(); return n; }
        }
        auto now = Clock::now();
        if (now-produced > (delivered ? 4s : 1800ms)) throw Failure("Encoder produced no frames");
        auto period = std::chrono::nanoseconds(1000000000 / fps);
        auto minInteractiveGap = std::chrono::nanoseconds(4000000);
        bool earlyWake = force || (pendingNudge && (now - submitted >= minInteractiveGap));
        if ((!earlyWake && now < next) || (enc.events && enc.inputs==0)) {
            auto wait = (!earlyWake && now < next) ? std::min<long long>(2, std::chrono::duration_cast<std::chrono::milliseconds>(next - now).count()) : 1LL;
            std::this_thread::sleep_for(std::chrono::milliseconds(std::max<long long>(1, wait)));
            return 0;
        }
        // Event-driven DXGI wait (2ms on interactive input nudge, 4ms steady-state) wakes immediately on DWM frame arrival.
        if (!capture.update(force || now-submitted >= 200ms, drawCursor, (force && capture.hasImage) ? 0 : (pendingNudge ? 2 : 4))) {
            return 0;
        }
        enc.feed(capture,force,now);
        force=false;
        pendingNudge=false;
        submitted=now;
        if (earlyWake && now < next) {
            next = now + period;
        } else {
            next = std::max(next+period,now+period/4);
        }
        // Harvest hardware encoder output immediately (~0.5-1.5ms on NVENC/AMF/QSV) instead of falling into an outer timer sleep.
        if (enc.events) {
            auto spinUntil = Clock::now() + 900us;
            while (!enc.outputs && Clock::now() < spinUntil) {
                enc.poll();
                if (enc.outputs) break;
                SwitchToThread();
            }
            if (!enc.outputs) {
                std::this_thread::sleep_for(1ms);
                enc.poll();
            }
        } else {
            enc.poll();
        }
        int n=enc.take(dst,capacity);
        if (n) { delivered=true; produced=Clock::now(); }
        return n;
    }
};
}
}

extern "C" void *video_open(int maxWidth, int maxHeight, int fps, int kbps, char *error, int cap) {
    try {
        if (maxWidth<64 || maxHeight<64 || fps<1 || fps>240 || kbps<250 || kbps>500000)
            throw stream::Failure("Invalid capture settings");
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
        auto v=std::make_unique<stream::Video>();
        v->fps=fps; v->kbps=kbps;
        try {
            v->capture.initialize(maxWidth,maxHeight,fps);
            if (!v->choose(true) && !v->choose(false))
                v->useSoftware(maxWidth, maxHeight);
        } catch (const stream::Failure &e) {
            if (v->capture.software || std::strstr(e.message, "0x80070005")) throw;
            v->useSoftware(maxWidth, maxHeight);
        }
        return v.release();
    } catch (const stream::Failure &e) { stream::report(error,cap,e.message); }
    catch (...) { stream::report(error,cap,"Video initialization failed"); }
    return nullptr;
}

extern "C" int video_read(void *handle, unsigned char *dst, int capacity, int key, int drawCursor, int nudge) {
    auto *v=static_cast<stream::Video *>(handle);
    if (!v || !dst || capacity<=0) return -1;
    try {
        try { return v->read(dst,capacity,key!=0,drawCursor!=0,nudge!=0); }
        catch (const stream::Failure &e) {
            if (v->capture.software || std::strstr(e.message, "0x80070005")) throw;
            if (v->encoder->gpu) {
                v->encoder.reset();
                if (v->choose(false)) return 0;
            }
            if (v->delivered) throw;
            v->useSoftware(v->capture.width, v->capture.height);
            return 0;
        }
    } catch (const stream::Failure &e) { stream::report(v->error,sizeof(v->error),e.message); }
    catch (...) { stream::report(v->error,sizeof(v->error),"Video capture failed"); }
    return -1;
}
extern "C" const char *video_error(void *v) { return static_cast<stream::Video *>(v)->error; }
extern "C" const char *video_info(void *v) { return static_cast<stream::Video *>(v)->info; }
extern "C" void video_timing(void *v, double *prepare, double *encode) {
    auto &encoder=static_cast<stream::Video *>(v)->encoder;
    *prepare=encoder->lastPrepare;
    *encode=encoder->lastEncode;
}
extern "C" void video_close(void *v) { delete static_cast<stream::Video *>(v); }
