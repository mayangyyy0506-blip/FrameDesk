#pragma once
#include "internal.hpp"
#include <mfapi.h>
#include <mfidl.h>

namespace stream {
// Compatibility source for drivers without Desktop Duplication or NV12
// video processing. Only read the current interactive primary desktop.
struct SoftwareCapture {
    HDC dc{};
    HBITMAP bitmap{};
    HGDIOBJ previous{};
    void *pixels{};
    int sourceW{}, sourceH{}, width{}, height{};

    ~SoftwareCapture() {
        if (previous) SelectObject(dc, previous);
        if (bitmap) DeleteObject(bitmap);
        if (dc) DeleteDC(dc);
    }

    void open(int maxW, int maxH) {
        sourceW = GetSystemMetrics(SM_CXSCREEN);
        sourceH = GetSystemMetrics(SM_CYSCREEN);
        if (sourceW < 64 || sourceH < 64) throw Failure("No interactive display");
        const double scale = std::min({1., double(std::min(maxW,1280))/sourceW,
                                           double(std::min(maxH,720))/sourceH});
        width = int(sourceW*scale + 1e-6) & ~1;
        height = int(sourceH*scale + 1e-6) & ~1;
        if (width < 64 || height < 64) throw Failure("Video extent too small");
        dc = CreateCompatibleDC(nullptr);
        if (!dc) throw Failure("Desktop memory DC");
        BITMAPINFO info{};
        auto &h = info.bmiHeader;
        h.biSize = sizeof(h);
        h.biWidth = width;
        h.biHeight = -height;
        h.biPlanes = 1;
        h.biBitCount = 32;
        h.biCompression = BI_RGB;
        bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &pixels, nullptr, 0);
        if (!bitmap || !pixels) throw Failure("Desktop bitmap");
        previous = SelectObject(dc, bitmap);
        if (!previous || previous == HGDI_ERROR) throw Failure("Select desktop bitmap");
        SetStretchBltMode(dc, COLORONCOLOR);
    }

    void update(bool drawCursor) {
        if (sourceW != GetSystemMetrics(SM_CXSCREEN) || sourceH != GetSystemMetrics(SM_CYSCREEN))
            throw Failure("Desktop changed");
        HDC screen = GetDC(nullptr);
        if (!screen) throw Failure("Desktop unavailable");
        const BOOL ok = StretchBlt(dc, 0, 0, width, height, screen, 0, 0, sourceW, sourceH, SRCCOPY);
        ReleaseDC(nullptr, screen);
        if (!ok) throw Failure("Desktop capture unavailable");
        CURSORINFO c{};
        c.cbSize = sizeof(c);
        ICONINFO icon{};
        if (drawCursor && GetCursorInfo(&c) && (c.flags & CURSOR_SHOWING) && GetIconInfo(c.hCursor, &icon)) {
            DrawIconEx(dc, MulDiv(c.ptScreenPos.x - int(icon.xHotspot), width, sourceW),
                       MulDiv(c.ptScreenPos.y - int(icon.yHotspot), height, sourceH), c.hCursor,
                       MulDiv(GetSystemMetrics(SM_CXCURSOR), width, sourceW),
                       MulDiv(GetSystemMetrics(SM_CYCURSOR), height, sourceH), 0, nullptr, DI_NORMAL);
            if (icon.hbmColor) DeleteObject(icon.hbmColor);
            if (icon.hbmMask) DeleteObject(icon.hbmMask);
        }
        GdiFlush();
    }

    ComPtr<IMFMediaBuffer> convert() const {
        const DWORD size = width*height*3/2;
        ComPtr<IMFMediaBuffer> buffer;
        check(MFCreateMemoryBuffer(size, &buffer), "Software NV12 allocation");
        BYTE *dst{};
        check(buffer->Lock(&dst, nullptr, nullptr), "Software NV12 lock");
        // BT.709 limited range, one averaged U/V pair per 2x2 block.
        auto src = static_cast<const BYTE *>(pixels);
        BYTE *uv = dst + width*height;
        for (int y = 0; y < height; y += 2) {
            for (int x = 0; x < width; x += 2) {
                int r = 0, g = 0, b = 0;
                for (int j = 0; j < 2; ++j) {
                    for (int i = 0; i < 2; ++i) {
                        int k = (y+j)*width+x+i;
                        auto p = src + 4*k;
                        dst[k] = BYTE(16 + ((47*p[2] + 157*p[1] + 16*p[0]+128)>>8));
                        r += p[2]; g += p[1]; b += p[0];
                    }
                }
                *uv++ = BYTE(128 + ((112*b - 87*g - 25*r + 512)>>10));
                *uv++ = BYTE(128 + ((112*r - 102*g - 10*b + 512)>>10));
            }
        }
        check(buffer->Unlock(), "Software NV12 unlock");
        check(buffer->SetCurrentLength(size), "Software NV12 size");
        return buffer;
    }
};
}
