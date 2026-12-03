//  The video's frame rate from AVPlayerItemTrack.currentVideoFrameRate readings.
//  Netflix's tracks report no nominal rate, and the readings are low while playback
//  gets going (19-23 for 23.976 video), so only a standard rate that two windows of
//  readings in a row land on is believed. Plain C, so it can be checked on any host.

#ifndef NXFRAMERATE_H
#define NXFRAMERATE_H

#include <math.h>
#include <stddef.h>

#define NX_RATE_WINDOW 120     // readings per window: about 2 s at 60 Hz
#define NX_RATE_TOLERANCE 0.6  // fps: an average further than this from every standard rate is not used

typedef struct {
    double sum;
    unsigned count;    // readings in the open window
    unsigned windows;  // windows closed
    double average;    // of the last closed window
    double candidate;  // the standard rate it landed on; 0 = none
} NXRateMeter;

// The standard rate nearest fps, or 0 if none is within the tolerance.
static inline double NXStandardRate(double fps) {
    static const double standard[] = { 24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 50, 60000.0 / 1001, 60 };
    double best = 0;
    double distance = NX_RATE_TOLERANCE;
    for (size_t i = 0; i < sizeof(standard) / sizeof(standard[0]); i++) {
        if (fabs(standard[i] - fps) <= distance) {
            best = standard[i];
            distance = fabs(standard[i] - fps);
        }
    }
    return best;
}

// Takes one reading. Returns the frame rate once two windows in a row agree on it, else 0.
static inline double NXRateMeterAdd(NXRateMeter* m, double fps) {
    if (!(fps > 1)) {
        return 0;
    }
    m->sum += fps;
    if (++m->count < NX_RATE_WINDOW) {
        return 0;
    }
    m->average = m->sum / m->count;
    m->sum = 0;
    m->count = 0;
    m->windows++;
    double rate = NXStandardRate(m->average);
    // Measuring can't tell 24, 30 and 60 from their 1000/1001 forms; Netflix's film is 23.976.
    if (rate == 24 || rate == 30 || rate == 60) {
        rate = rate * 1000 / 1001;
    }
    double previous = m->candidate;
    m->candidate = rate;
    return rate > 0 && fabs(rate - previous) < 0.001 ? rate : 0;
}

// Playback paused or changed speed: the open window and the run of agreement start over.
static inline void NXRateMeterInterrupt(NXRateMeter* m) {
    m->sum = 0;
    m->count = 0;
    m->candidate = 0;
}

#endif
