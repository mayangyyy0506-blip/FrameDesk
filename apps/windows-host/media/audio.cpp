#include "media.h"
#include "internal.hpp"
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <ks.h>
#include <ksmedia.h>
#include <cmath>

namespace stream {
namespace {
struct Audio {
    Apartment apartment;
    ComPtr<IAudioClient> client;
    ComPtr<IAudioCaptureClient> capture;
    unsigned int rate{}, channels{}, bytes{}, stride{};
    bool floating{};
    bool started{};
    unsigned phase{};
    std::vector<short> samples;
    size_t next{};

    void start() {
        ComPtr<IMMDeviceEnumerator> devices;
        ComPtr<IMMDevice> endpoint;
        check(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER,
                               IID_PPV_ARGS(&devices)), "WASAPI enumeration");
        check(devices->GetDefaultAudioEndpoint(eRender, eConsole, &endpoint), "Default sound output");
        check(endpoint->Activate(__uuidof(IAudioClient), CLSCTX_INPROC_SERVER, nullptr,
                                 reinterpret_cast<void**>(client.GetAddressOf())), "WASAPI activation");
        WAVEFORMATEX *raw = nullptr;
        check(client->GetMixFormat(&raw), "Mix format");
        std::unique_ptr<WAVEFORMATEX, decltype(&CoTaskMemFree)> mix(raw, CoTaskMemFree);
        rate = raw->nSamplesPerSec;
        channels = raw->nChannels;
        bytes = raw->wBitsPerSample / 8;
        stride = raw->nBlockAlign;
        floating = raw->wFormatTag == WAVE_FORMAT_IEEE_FLOAT;
        bool pcm = raw->wFormatTag == WAVE_FORMAT_PCM;
        if (raw->wFormatTag == WAVE_FORMAT_EXTENSIBLE && raw->cbSize >= 22) {
            auto ext = reinterpret_cast<WAVEFORMATEXTENSIBLE *>(raw);
            floating = IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT);
            pcm = IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_PCM);
        }
        if (rate < 8000 || rate > 384000 || !channels || stride < channels * bytes ||
            !((floating && bytes == 4) || (pcm && (bytes == 2 || bytes == 3 || bytes == 4)))) {
            throw Failure("Unsupported sound output format");
        }
        check(client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK,
                                 400000, 0, raw, nullptr), "WASAPI loopback");
        check(client->GetService(IID_PPV_ARGS(&capture)), "Loopback capture service");
        check(client->Start(), "Loopback start");
        started = true;
    }

    ~Audio() { if (started) client->Stop(); }

    short sample(const BYTE *src) const {
        if (!src) return 0;
        if (floating) {
            float v;
            std::memcpy(&v, src, sizeof(v));
            if (!std::isfinite(v)) return 0;
            return static_cast<short>(std::clamp(v * 32768.f, -32768.f, 32767.f));
        }
        short v;
        std::memcpy(&v, src + bytes - 2, sizeof(v)); // PCM is left-aligned, little endian.
        return v;
    }

    bool refill() {
        UINT32 n = 0;
        check(capture->GetNextPacketSize(&n), "Loopback status");
        if (!n) return false;
        DWORD flags = 0;
        BYTE *data = nullptr;
        const auto hr = capture->GetBuffer(&data, &n, &flags, nullptr, nullptr);
        if (hr == AUDCLNT_S_BUFFER_EMPTY) return false;
        check(hr, "Loopback packet");
        struct Release {
            IAudioCaptureClient *device;
            UINT32 count;
            ~Release() { device->ReleaseBuffer(count); }
        } release{capture.Get(), n};
        if (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) phase = 0;
        if (flags & AUDCLNT_BUFFERFLAGS_SILENT) data = nullptr;
        samples.clear();
        next = 0;
        // WASAPI's native format avoids dependence on automatic loopback conversion.
        // Read front left/right on multichannel devices, duplicate mono.
        for (unsigned i = 0; i < n; ++i) {
            const auto *p = data ? data + size_t(i) * stride : nullptr;
            phase += 48000;
            while (phase >= rate) {
                samples.push_back(sample(p));
                samples.push_back(sample((p && channels > 1) ? p + bytes : p));
                phase -= rate;
            }
        }
        return !samples.empty();
    }

    int read(short *out, int frames) {
        int written = 0;
        while (written < frames) {
            if (next == samples.size() && !refill()) break;
            size_t pairs = std::min((samples.size() - next) / 2, size_t(frames - written));
            std::copy_n(samples.data() + next, pairs * 2, out + written * 2);
            next += 2 * pairs;
            written += int(pairs);
        }
        return written;
    }
};
} // namespace
} // namespace stream

extern "C" void *audio_open(char *error, int cap) {
    try {
        auto a = std::make_unique<stream::Audio>();
        a->start();
        return a.release();
    } catch (const stream::Failure &e) { stream::report(error, cap, e.message); }
    catch (...) { stream::report(error, cap, "Audio allocation failed"); }
    return nullptr;
}

extern "C" int audio_read(void *handle, short *dest, int frames) {
    if (!handle || !dest || frames < 0 || frames > 48000) return -1;
    try { return static_cast<stream::Audio *>(handle)->read(dest, frames); }
    catch (...) { return -1; }
}

extern "C" void audio_close(void *handle) { delete static_cast<stream::Audio *>(handle); }
