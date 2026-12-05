// Where on the screen each gesture may start. Plain C, no UIKit.
#ifndef NXGESTUREZONES_H
#define NXGESTUREZONES_H

// Vertical swipes, as in Outplayer (2026.13, its GesturesController): judged by
// where the finger first touched, the left 30 % of the screen is brightness, the
// right 30 % volume, and the middle does nothing.
#define NXZ_STRIP 0.3

typedef enum { NXZoneMiddle, NXZoneBrightness, NXZoneVolume } NXZone;

static inline NXZone nxz_vertical(double x, double width) {
    if (width <= 0) {
        return NXZoneMiddle;
    }
    if (x >= width * (1 - NXZ_STRIP)) {
        return NXZoneVolume;
    }
    return x <= width * NXZ_STRIP ? NXZoneBrightness : NXZoneMiddle;
}

// Netflix's timeline: while its controls show, a "Remaining Time" element sits on
// the scrubber's row at the bottom. From a little above that row down to the bottom
// edge, holds and sideways swipes belong to Netflix; brightness and volume swipes
// start there too (nxz_swipe_on_row).
#define NXZ_TIMELINE_REACH 44.0    // points above the element's middle
#define NXZ_TIMELINE_LOWEST 0.55   // an element higher up than this is not the timeline's

// `labelMidY`: the element's middle; `height`: the screen's. 1 if a touch at `y` is
// the timeline's.
static inline int nxz_on_timeline(double y, double labelMidY, double height) {
    if (height <= 0 || labelMidY < height * NXZ_TIMELINE_LOWEST || labelMidY > height) {
        return 0;
    }
    return y >= labelMidY - NXZ_TIMELINE_REACH;
}

// A swipe that starts on the timeline's row is ours only if it is going to be
// brightness or volume: up or down, in a side zone. `vx`, `vy`: its velocity.
static inline int nxz_swipe_on_row(double vx, double vy, double x, double width) {
    return vy * vy > vx * vx && nxz_vertical(x, width) != NXZoneMiddle;
}

#endif
