#include "internal.hpp"
#include "media.h"
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>

#ifndef AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
#define AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM 0x80000000
#endif
#ifndef AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
#define AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY 0x08000000
#endif

namespace stream {
namespace {

struct AudioOut {
    Apartment apartment;
    ComPtr<IAudioClient> client;
    ComPtr<IAudioRenderClient> render;
    UINT32 bufferFrames{};
    bool started{};

    void start() {
        ComPtr<IMMDeviceEnumerator> devices;
        ComPtr<IMMDevice> endpoint;
        check(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER,
                               IID_PPV_ARGS(&devices)), "WASAPI render enum");
        check(devices->GetDefaultAudioEndpoint(eRender, eConsole, &endpoint), "Default render endpoint");
        check(endpoint->Activate(__uuidof(IAudioClient), CLSCTX_INPROC_SERVER, nullptr,
                                 reinterpret_cast<void **>(client.GetAddressOf())), "WASAPI render activate");
        WAVEFORMATEX fmt{};
        fmt.wFormatTag = WAVE_FORMAT_PCM;
        fmt.nChannels = 2;
        fmt.nSamplesPerSec = 48000;
        fmt.wBitsPerSample = 16;
        fmt.nBlockAlign = 4;
        fmt.nAvgBytesPerSec = 48000 * 4;

        // 80ms buffer with automatic sample-rate conversion to match any Windows audio device.
        const DWORD flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
        check(client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 800000, 0, &fmt, nullptr), "WASAPI render init");
        check(client->GetBufferSize(&bufferFrames), "WASAPI render buffer size");
        check(client->GetService(IID_PPV_ARGS(&render)), "WASAPI render service");
        check(client->Start(), "WASAPI render start");
        started = true;
    }

    ~AudioOut() {
        if (started && client) client->Stop();
    }

    void write(const short *pcm, int frames, float volume) {
        if (!started || !pcm || frames <= 0 || bufferFrames == 0) return;
        UINT32 padding = 0;
        if (FAILED(client->GetCurrentPadding(&padding))) return;
        // Drop if queue is already backing up past ~65ms to keep remote audio lip-synced.
        if (padding > 3200) return;
        UINT32 avail = bufferFrames > padding ? bufferFrames - padding : 0;
        UINT32 count = std::min<UINT32>(avail, UINT32(frames));
        if (count == 0) return;
        BYTE *dst = nullptr;
        if (FAILED(render->GetBuffer(count, &dst)) || !dst) return;
        const float gain = std::clamp(volume, 0.0f, 1.0f);
        if (gain <= 0.0001f) {
            std::memset(dst, 0, size_t(count) * 4);
        } else if (gain >= 0.999f) {
            std::memcpy(dst, pcm, size_t(count) * 4);
        } else {
            auto *out = reinterpret_cast<short *>(dst);
            const size_t total = size_t(count) * 2;
            for (size_t i = 0; i < total; ++i) {
                float v = float(pcm[i]) * gain;
                out[i] = short(std::clamp(v, -32768.0f, 32767.0f));
            }
        }
        render->ReleaseBuffer(count, 0);
    }
};

} // namespace
} // namespace stream

extern "C" void *audio_out_open(char *error, int cap) {
    try {
        auto a = std::make_unique<stream::AudioOut>();
        a->start();
        return a.release();
    } catch (const stream::Failure &e) { stream::report(error, cap, e.message); }
    catch (...) { stream::report(error, cap, "Audio playback init failed"); }
    return nullptr;
}

extern "C" void audio_out_write(void *handle, const short *pcm, int frames, float volume) {
    if (!handle || !pcm || frames <= 0) return;
    try { static_cast<stream::AudioOut *>(handle)->write(pcm, frames, volume); }
    catch (...) {}
}

extern "C" void audio_out_close(void *handle) {
    delete static_cast<stream::AudioOut *>(handle);
}
