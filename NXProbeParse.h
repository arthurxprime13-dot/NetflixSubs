//  Parsing for the timing probe: an HLS playlist's segment durations, and run-length
//  listing of long duration tables. Plain C, so it can be checked on any host.

#ifndef NXPROBEPARSE_H
#define NXPROBEPARSE_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef struct {
    size_t variants;         // #EXT-X-STREAM-INF lines (a master playlist has some)
    size_t iframeVariants;   // #EXT-X-I-FRAME-STREAM-INF lines
    int iframesOnly;         // #EXT-X-I-FRAMES-ONLY
    size_t segments;         // #EXTINF lines with a readable duration
    size_t stored;           // how many of those fit the caller's array
    size_t unreadable;       // #EXTINF lines without a usable number
    size_t byteRanges;       // #EXT-X-BYTERANGE lines
    size_t discontinuities;  // #EXT-X-DISCONTINUITY lines
    uint64_t totalMs;
} NXPPlaylist;

static inline int nxp_starts(const char* line, size_t length, const char* prefix) {
    size_t n = strlen(prefix);
    return length >= n && memcmp(line, prefix, n) == 0;
}

// "6.006,..." -> 6006. The fourth decimal rounds. Locale-independent; 0 if unusable.
static inline int nxp_milliseconds(const char* s, size_t length, uint32_t* ms) {
    size_t i = 0;
    uint64_t whole = 0;
    int digits = 0;
    for (; i < length && s[i] >= '0' && s[i] <= '9'; i++, digits++) {
        whole = whole * 10 + (uint64_t)(s[i] - '0');
        if (whole > 100000) {
            return 0;
        }
    }
    if (!digits) {
        return 0;
    }
    uint64_t value = whole * 1000;
    if (i < length && s[i] == '.') {
        uint64_t unit = 100;
        for (i++; i < length && s[i] >= '0' && s[i] <= '9'; i++) {
            if (unit) {
                value += (uint64_t)(s[i] - '0') * unit;
                unit /= 10;
            } else {
                value += s[i] >= '5';
                break;
            }
        }
    }
    *ms = (uint32_t)value;
    return 1;
}

// Reads a playlist. Returns 0 if the text is not one. ms receives up to capacity
// segment durations, in milliseconds.
static inline int nxp_parse_playlist(const char* text, size_t length, uint32_t* ms, size_t capacity, NXPPlaylist* out) {
    memset(out, 0, sizeof(*out));
    if (!text || !nxp_starts(text, length, "#EXTM3U")) {
        return 0;
    }
    for (size_t at = 0; at < length;) {
        const char* line = text + at;
        const char* end = (const char*)memchr(line, '\n', length - at);
        size_t n = end ? (size_t)(end - line) : length - at;
        at += n + 1;
        if (nxp_starts(line, n, "#EXTINF:")) {
            uint32_t value = 0;
            if (!nxp_milliseconds(line + 8, n - 8, &value)) {
                out->unreadable++;
                continue;
            }
            if (out->stored < capacity) {
                ms[out->stored++] = value;
            }
            out->segments++;
            out->totalMs += value;
        } else if (nxp_starts(line, n, "#EXT-X-STREAM-INF:")) {
            out->variants++;
        } else if (nxp_starts(line, n, "#EXT-X-I-FRAME-STREAM-INF:")) {
            out->iframeVariants++;
        } else if (nxp_starts(line, n, "#EXT-X-I-FRAMES-ONLY")) {
            out->iframesOnly = 1;
        } else if (nxp_starts(line, n, "#EXT-X-BYTERANGE:")) {
            out->byteRanges++;
        } else if (nxp_starts(line, n, "#EXT-X-DISCONTINUITY") && !nxp_starts(line, n, "#EXT-X-DISCONTINUITY-")) {
            out->discontinuities++;
        }
    }
    return 1;
}

// How many equal values start at values[i] (i < count).
static inline size_t nxp_run(const uint32_t* values, size_t count, size_t i) {
    size_t j = i + 1;
    while (j < count && values[j] == values[i]) {
        j++;
    }
    return j - i;
}

// FNV-1a, to recognise a table already written.
static inline uint64_t nxp_hash(const void* bytes, size_t length) {
    const uint8_t* p = (const uint8_t*)bytes;
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < length; i++) {
        h = (h ^ p[i]) * 1099511628211ull;
    }
    return h;
}

#endif
