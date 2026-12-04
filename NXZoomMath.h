// Pinch zoom after Outplayer 2026.13 (read from its VideoViewportGeometry and
// VideoViewportView). Plain C, no UIKit.
//
// Scales are relative to the picture fitted to the whole screen (= 1). The levels
// are "fit inside the safe area", "fit" and "fill the screen"; a pinch runs freely
// from the lowest level to max(2 x fill, 4 x safe), and letting go within 8 % of a
// level takes that level.
#ifndef NXZOOMMATH_H
#define NXZOOMMATH_H

#include <math.h>

#define NXZ_SAME_LEVEL 0.005  // levels closer than this (log of the ratio) are one
#define NXZ_SNAP 0.08         // how close (as a ratio - 1) a level takes the pinch

typedef enum { NXLevelNone = -1, NXLevelSafe, NXLevelFit, NXLevelFill, NXLevelNetflix } NXLevelKind;

typedef struct {
    double fitW, fitH;  // the picture fitted to the whole screen
    double fill;        // the scale that fills the screen
    double min, max;
    int count;
    double scale[4];
    NXLevelKind kind[4];
} NXZoomLevels;

static inline int nxzoom_same(double a, double b) {
    return a > 0 && b > 0 && fabs(log(a / b)) <= NXZ_SAME_LEVEL;
}

static inline void nxzoom_add(NXZoomLevels* levels, double scale, NXLevelKind kind) {
    for (int i = 0; i < levels->count; i++) {
        if (nxzoom_same(levels->scale[i], scale)) {
            return;
        }
    }
    levels->scale[levels->count] = scale;
    levels->kind[levels->count] = kind;
    levels->count++;
}

// aspect: the picture's width / height. safeW, safeH: the screen inside its safe area.
// netflix: the scale Netflix itself shows the picture at. count is 0 for sizes that
// make no sense.
static inline NXZoomLevels nxzoom_levels(double aspect, double screenW, double screenH, double safeW, double safeH,
                                         double netflix) {
    NXZoomLevels levels = { 0 };
    if (!(aspect > 0) || !(screenW > 0) || !(screenH > 0) || !(netflix > 0) || !isfinite(aspect) || !isfinite(netflix)) {
        return levels;
    }
    int tall = screenW / screenH >= aspect;  // the screen is wider than the picture
    levels.fitW = tall ? screenH * aspect : screenW;
    levels.fitH = tall ? screenH : screenW / aspect;
    levels.fill = tall ? screenW / levels.fitW : screenH / levels.fitH;
    double safe = 1;
    if (safeW > 0 && safeH > 0) {
        double w = safeW / safeH >= aspect ? safeH * aspect : safeW;
        safe = w / levels.fitW;
    }
    // "Fit" first: where the safe area changes nothing, the one level is named so.
    nxzoom_add(&levels, 1, NXLevelFit);
    nxzoom_add(&levels, safe, NXLevelSafe);
    nxzoom_add(&levels, levels.fill, NXLevelFill);
    nxzoom_add(&levels, netflix, NXLevelNetflix);
    levels.min = fmin(fmin(safe, 1), netflix);
    levels.max = fmax(fmax(2 * levels.fill, 4 * safe), netflix);
    return levels;
}

// The level within snapping distance of `scale`, or -1.
static inline int nxzoom_snap(const NXZoomLevels* levels, double scale) {
    int best = -1;
    double away = NXZ_SNAP;
    for (int i = 0; i < levels->count; i++) {
        double ratio = scale / levels->scale[i];
        double d = (ratio < 1 ? 1 / ratio : ratio) - 1;
        if (d <= away) {
            away = d;
            best = i;
        }
    }
    return best;
}

static inline int nxzoom_find(const NXZoomLevels* levels, NXLevelKind kind) {
    for (int i = 0; i < levels->count; i++) {
        if (levels->kind[i] == kind) {
            return i;
        }
    }
    return -1;
}

static inline double nxzoom_clamp(const NXZoomLevels* levels, double scale) {
    return fmax(levels->min, fmin(levels->max, scale));
}

// While the fingers are down the picture gives a little past the ends.
static inline double nxzoom_stretch(const NXZoomLevels* levels, double scale) {
    if (scale > levels->max) {
        return levels->max * pow(scale / levels->max, 0.25);
    }
    if (scale < levels->min && scale > 0) {
        return levels->min * pow(scale / levels->min, 0.25);
    }
    return scale;
}

// How far the picture's middle may sit from the screen's along one side: it stays
// centred while smaller than the screen, and never shows a gap when larger.
static inline double nxzoom_offset(double offset, double picture, double screen) {
    double room = fmax(0, (picture - screen) / 2);
    return fmax(-room, fmin(room, offset));
}

// The offset that keeps the spot under the fingers there: `start` and `offset` are
// the fingers and the picture when the pinch began, `ratio` the scale since then.
static inline double nxzoom_follow(double finger, double start, double offset, double ratio) {
    return finger - (start - offset) * ratio;
}

#endif
