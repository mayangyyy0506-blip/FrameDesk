#pragma once

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <vector>

namespace stream {
// Some MFTs deliver Annex B SPS/PPS only in the output media type.
// Always transmit parameter sets alongside IDRs, including after a PLI.
struct H264 {
    using Byte = std::uint8_t;
    using Bytes = std::vector<Byte>;
    struct Unit { const Byte *p; size_t n; };
    Bytes sps, pps;
    unsigned lengthSize = 4;
    bool avcc = false;

    static size_t next(const Byte *p, size_t n, size_t i) {
        for (; i + 2 < n; ++i) {
            if (p[i] == 0 && p[i+1] == 0 && p[i+2] == 1) return i;
        }
        return n;
    }

    static bool prefixed(const Byte *p, size_t n, unsigned len, std::vector<Unit> &units) {
        for (size_t i = 0; i < n;) {
            if (n - i < len) return false;
            size_t cnt = 0;
            for (unsigned j = 0; j < len; ++j) cnt = cnt * 256 + p[i++];
            if (!cnt || cnt > n - i || units.size() >= 4096) return false;
            units.push_back({p + i, cnt});
            i += cnt;
        }
        return !units.empty();
    }

    bool split(const Byte *p, size_t n, std::vector<Unit> &units) const {
        if (avcc && prefixed(p, n, lengthSize, units)) return true;
        units.clear();
        size_t code = next(p, n, 0);
        if (code == n || code > 1 || (code == 1 && p[0] != 0))
            return prefixed(p, n, lengthSize, units);
        while (code < n) {
            size_t start = code + 3;
            code = next(p, n, start);
            size_t end = code;
            while (end > start && !p[end-1]) --end;
            if (end == start || units.size() >= 4096) return false;
            units.push_back({p + start, end - start});
        }
        return !units.empty();
    }

    void remember(Unit u) {
        if ((u.p[0] & 31) == 7) sps.assign(u.p, u.p + u.n);
        if ((u.p[0] & 31) == 8) pps.assign(u.p, u.p + u.n);
    }

    void config(const Byte *p, size_t n) {
        if (n >= 7 && p[0] == 1) {
            avcc = true;
            lengthSize = (p[4] & 3) + 1;
            size_t i = 5;
            for (int group = 0; group < 2 && i < n; ++group) {
                int count = p[i++] & (group ? 255 : 31);
                for (int j = 0; j < count; ++j) {
                    if (n - i < 2) return;
                    size_t len = p[i] * 256 + p[i+1];
                    i += 2;
                    if (!len || len > n - i) return;
                    remember({p+i, len});
                    i += len;
                }
            }
        } else {
            std::vector<Unit> units;
            if (split(p, n, units)) for (auto u : units) remember(u);
        }
    }

    int copy(const Byte *p, size_t n, Byte *out, size_t cap) {
        std::vector<Unit> units;
        if (!split(p, n, units)) return -1;
        bool idr = false, picture = false;
        for (auto u : units) {
            remember(u);
            unsigned type = u.p[0] & 31;
            if (type == 5) idr = true;
            if (type == 1 || type == 5) picture = true;
        }
        if (!picture) return 0;
        size_t pos = 0;
        auto put = [&](Unit u) {
            if (u.n == 0 || cap-pos < 4 || u.n > cap-pos-4) return false;
            out[pos++] = 0;
            out[pos++] = 0;
            out[pos++] = 0;
            out[pos++] = 1;
            std::memcpy(out+pos, u.p, u.n);
            pos += u.n;
            return true;
        };
        if (idr && (!put({sps.data(), sps.size()}) || !put({pps.data(), pps.size()}))) return -1;
        for (auto u : units) {
            unsigned type = u.p[0] & 31;
            if (type == 9 || (idr && (type == 7 || type == 8))) continue;
            if (!put(u)) return -1;
        }
        return static_cast<int>(pos);
    }
};
} // namespace stream
