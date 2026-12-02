#import "NXSync.h"

@implementation NXSyncResult
- (NSString*)summary {
    NSString* drift = fabs(self.rate - 1) > 1e-6
                          ? [NSString stringWithFormat:@", speed %+.0f ppm", (self.rate - 1) * 1e6]
                          : @"";
    return [NSString stringWithFormat:@"delay %+.2f s%@, %lu of %lu lines matched, spread %.2f s%@", self.delay, drift,
                                      (unsigned long)self.matched, (unsigned long)self.cues, self.spread,
                                      self.confident ? @"" : @" (not sure)"];
}
@end

static const double kSearch = 120;      // offsets tried: ±2 minutes
static const double kCoarseStep = 0.1;
static const double kFineStep = 0.01;
static const double kCap = 1.0;         // a cue further than this from any line counts as this far
static const double kPairWindow = 0.6;  // a cue and a line this close are a match

// Distance from t to the nearest value in sorted a[0..n).
static double NXNearest(const double* a, NSUInteger n, double t, double* found) {
    NSUInteger lo = 0, hi = n;
    while (lo < hi) {
        NSUInteger mid = (lo + hi) / 2;
        if (a[mid] < t) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    double best = INFINITY;
    double value = NAN;
    for (NSUInteger i = lo > 0 ? lo - 1 : 0; i <= lo && i < n; i++) {
        double d = fabs(a[i] - t);
        if (d < best) {
            best = d;
            value = a[i];
        }
    }
    if (found) {
        *found = value;
    }
    return best;
}

static double NXScore(const double* nf, NSUInteger n, const double* fs, NSUInteger m, double offset) {
    double score = 0;
    for (NSUInteger i = 0; i < n; i++) {
        score += MIN(NXNearest(fs, m, nf[i] + offset, NULL), kCap);
    }
    return score;
}

static int NXCompareDoubles(const void* a, const void* b) {
    double x = *(const double*)a, y = *(const double*)b;
    return x < y ? -1 : x > y;
}

static double NXMedian(double* v, NSUInteger n) {
    if (n == 0) {
        return 0;
    }
    qsort(v, n, sizeof(double), NXCompareDoubles);
    return n % 2 ? v[n / 2] : (v[n / 2 - 1] + v[n / 2]) / 2;
}

NXSyncResult* NXMatchTimings(NSArray<NSValue*>* netflix, NSArray<NSValue*>* fansub) {
    NXSyncResult* result = [NXSyncResult new];
    result.rate = 1;
    NSUInteger n = netflix.count, m = fansub.count;
    result.cues = n;
    if (n == 0 || m == 0) {
        return result;
    }
    double* nf = malloc(n * sizeof(double));
    double* fs = malloc(m * sizeof(double));
    for (NSUInteger i = 0; i < n; i++) {
        nf[i] = netflix[i].CGPointValue.x;
    }
    for (NSUInteger j = 0; j < m; j++) {
        fs[j] = fansub[j].CGPointValue.x;
    }
    qsort(nf, n, sizeof(double), NXCompareDoubles);
    qsort(fs, m, sizeof(double), NXCompareDoubles);

    // Fansub time ≈ Netflix time + offset: the offset that puts most cues on a line.
    double bestOffset = 0, bestScore = INFINITY;
    for (double o = -kSearch; o <= kSearch; o += kCoarseStep) {
        double s = NXScore(nf, n, fs, m, o);
        if (s < bestScore) {
            bestScore = s;
            bestOffset = o;
        }
    }
    double center = bestOffset;
    for (double o = center - kCoarseStep; o <= center + kCoarseStep; o += kFineStep) {
        double s = NXScore(nf, n, fs, m, o);
        if (s < bestScore) {
            bestScore = s;
            bestOffset = o;
        }
    }

    // The cues that land on a line, and a fit through them.
    double* px = malloc(n * sizeof(double));
    double* py = malloc(n * sizeof(double));
    NSUInteger k = 0;
    for (NSUInteger i = 0; i < n; i++) {
        double line;
        if (NXNearest(fs, m, nf[i] + bestOffset, &line) <= kPairWindow) {
            px[k] = nf[i];
            py[k] = line;
            k++;
        }
    }
    double rate = 1, intercept = bestOffset;
    double* diffs = malloc(MAX(k, 1) * sizeof(double));
    if (k >= 8 && px[k - 1] - px[0] >= 300) {
        double sx = 0, sy = 0, sxx = 0, sxy = 0;
        for (NSUInteger i = 0; i < k; i++) {
            sx += px[i];
            sy += py[i];
            sxx += px[i] * px[i];
            sxy += px[i] * py[i];
        }
        double denominator = k * sxx - sx * sx;
        double a = denominator != 0 ? (k * sxy - sx * sy) / denominator : 1;
        if (fabs(a - 1) <= 0.002) {  // more than 0.2 % would be a different cut, not drift
            rate = a;
            intercept = (sy - a * sx) / k;
        }
    }
    if (rate == 1) {
        for (NSUInteger i = 0; i < k; i++) {
            diffs[i] = py[i] - px[i];
        }
        intercept = k ? NXMedian(diffs, k) : bestOffset;
    }
    for (NSUInteger i = 0; i < k; i++) {
        diffs[i] = fabs(py[i] - (rate * px[i] + intercept));
    }
    double spread = NXMedian(diffs, k);

    result.rate = rate;
    result.delay = -intercept;  // fansub time = player * rate - delay
    result.matched = k;
    result.spread = spread;
    result.confident = k >= 8 && k * 2 >= n && spread <= 0.35;
    free(nf);
    free(fs);
    free(px);
    free(py);
    free(diffs);
    return result;
}
