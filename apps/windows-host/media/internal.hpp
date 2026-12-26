#pragma once

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0a00
#endif
#include <windows.h>
#include <wrl/client.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <memory>
#include <vector>

namespace stream {
using Microsoft::WRL::ComPtr;

struct Failure {
    char message[192];
    explicit Failure(const char *reason, HRESULT hr = S_OK) {
        if (FAILED(hr)) std::snprintf(message, sizeof(message), "%s (0x%08lx)", reason, (unsigned long)hr);
        else std::snprintf(message, sizeof(message), "%s", reason);
    }
};

inline void check(HRESULT hr, const char *stage) {
    if (FAILED(hr)) throw Failure(stage, hr);
}

inline void report(char *out, int size, const char *msg) {
    if (out && size > 0) std::snprintf(out, size_t(size), "%s", msg);
}

// Destruction follows all COM members in a handle.
struct Apartment {
    Apartment() { check(CoInitializeEx(nullptr, COINIT_MULTITHREADED), "COM MTA startup"); }
    Apartment(const Apartment &) = delete;
    ~Apartment() { CoUninitialize(); }
};
} // namespace stream
