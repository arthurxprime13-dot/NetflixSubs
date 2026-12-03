#import "NXSync.h"

@implementation NXSyncResult
- (NSString*)summary {
    NSString* drift = fabs(self.rate - 1) > 1e-6
                          ? [NSString stringWithFormat:@", speed %+.0f ppm", (self.rate - 1) * 1e6]
                          : @"";
    NSString* frames = self.snapped
                           ? [NSString stringWithFormat:@" = %ld frames (%lu of %lu votes; next %ld frames: %lu; before snapping %+.3f s)",
                                                        self.frames, (unsigned long)self.votes, (unsigned long)self.ballots,
                                                        self.runnerUp, (unsigned long)self.runnerUpVotes, self.rawDelay]
                           : [NSString stringWithFormat:@" (not snapped to frames: %lu of %lu votes for %ld)",
                                                        (unsigned long)self.votes, (unsigned long)self.ballots, self.frames];
    return [NSString stringWithFormat:@"delay %+.3f s%@%@, %lu of %lu lines matched, spread %.3f s%@", self.delay, frames,
                                      drift, (unsigned long)self.matched, (unsigned long)self.cues, self.spread,
                                      self.confident ? @"" : @" (not sure)"];
}
@end

static const double kSearch = 120;      // offsets tried: ±2 minutes
static const double kCoarseStep = 0.1;
static const double kFineStep = 0.01;
static const double kCap = 1.0;         // a cue further than this from any line counts as this far
static const double kPairWindow = 0.6;  // a cue and a line this close are a match
static const double kSnapTolerance = 0.05;  // of a frame: a time this close past a frame counts as on it
static const double kMaxSnapShift = 0.25;   // s: a frame vote this far from the plain fit is not trusted

double NXFirstFrameAtOrAfter(double t, double frame, double phase) {
    return phase + ceil((t - phase) / frame - kSnapTolerance) * frame;
}

double NXFrameShowingAt(double t, double frame, double phase) {
    return phase + floor((t - phase) / frame + kSnapTolerance) * frame;
}

// Index of the value nearest t in sorted a[0..n); its distance in *distance.
static NSUInteger NXNearest(const double* a, NSUInteger n, double t, double* distance) {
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
    NSUInteger index = NSNotFound;
    for (NSUInteger i = lo > 0 ? lo - 1 : 0; i <= lo && i < n; i++) {
        double d = fabs(a[i] - t);
        if (d < best) {
            best = d;
            index = i;
        }
    }
    *distance = best;
    return index;
}

static double NXScore(const double* nf, NSUInteger n, const double* fs, NSUInteger m, double offset) {
    double score = 0, d;
    for (NSUInteger i = 0; i < n; i++) {
        NXNearest(fs, m, nf[i] + offset, &d);
        score += MIN(d, kCap);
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

static NSArray<NSValue*>* NXSortedByStart(NSArray<NSValue*>* values) {
    return [values sortedArrayUsingComparator:^NSComparisonResult(NSValue* a, NSValue* b) {
        double x = a.CGPointValue.x, y = b.CGPointValue.x;
        return x < y ? NSOrderedAscending : x > y ? NSOrderedDescending : NSOrderedSame;
    }];
}

NXSyncResult* NXMatchTimings(NSArray<NSValue*>* netflix, NSArray<NSValue*>* fansub, double frame, double phase) {
    NXSyncResult* result = [NXSyncResult new];
    result.rate = 1;
    NSUInteger n = netflix.count, m = fansub.count;
    result.cues = n;
    if (n == 0 || m == 0) {
        return result;
    }
    if (!(frame > 0.01 && frame < 0.1)) {
        frame = 1001.0 / 24000;
    }
    if (!isfinite(phase)) {
        phase = 0;
    }
    phase = fmod(phase, frame);  // into (-frame/2, frame/2]: a grid 2 ms before 0 is -2 ms
    if (phase > frame / 2) {
        phase -= frame;
    } else if (phase <= -frame / 2) {
        phase += frame;
    }
    // Cues a seek cut short or ran backwards are dropped.
    NSMutableArray<NSValue*>* kept = [NSMutableArray array];
    for (NSValue* cue in netflix) {
        double length = cue.CGPointValue.y - cue.CGPointValue.x;
        if (length > 0 && length <= 15) {
            [kept addObject:cue];
        }
    }
    netflix = kept;
    n = netflix.count;
    result.cues = n;
    if (n == 0) {
        return result;
    }
    netflix = NXSortedByStart(netflix);
    fansub = NXSortedByStart(fansub);
    double* nf = malloc(n * sizeof(double));
    double* nfEnd = malloc(n * sizeof(double));
    double* fs = malloc(m * sizeof(double));
    double* fsEnd = malloc(m * sizeof(double));
    for (NSUInteger i = 0; i < n; i++) {
        nf[i] = netflix[i].CGPointValue.x;
        nfEnd[i] = netflix[i].CGPointValue.y;
    }
    for (NSUInteger j = 0; j < m; j++) {
        fs[j] = fansub[j].CGPointValue.x;
        fsEnd[j] = fansub[j].CGPointValue.y;
    }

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
    NSUInteger* pairCue = malloc(n * sizeof(NSUInteger));
    NSUInteger* pairLine = malloc(n * sizeof(NSUInteger));
    NSUInteger k = 0;
    for (NSUInteger i = 0; i < n; i++) {
        double d;
        NSUInteger j = NXNearest(fs, m, nf[i] + bestOffset, &d);
        if (j != NSNotFound && d <= kPairWindow) {
            px[k] = nf[i];
            py[k] = fs[j];
            pairCue[k] = i;
            pairLine[k] = j;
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
    result.rawDelay = result.delay;
    result.matched = k;
    result.spread = spread;
    result.confident = k >= 8 && k * 2 >= n && spread <= 0.35;

    // Frame votes: a matched start shows on Netflix frame P and on the fansub's frame Q;
    // P - Q is the delay in whole frames for every line both sides start on the same
    // frame. The most voted count wins if it is clear. Ends don't vote: Netflix ends a
    // cue 2 frames before the next one (its gap rule), so ends come out frames short
    // (Dragon Maid S01E03 on device: starts 18 votes for 21 frames, ends mostly 19).
    if (rate == 1 && k > 0) {
        NSMutableDictionary<NSNumber*, NSNumber*>* tally = [NSMutableDictionary dictionary];
        NSUInteger ballots = 0;
        for (NSUInteger p = 0; p < k; p++) {
            double pairs[2][2] = { { nf[pairCue[p]], fs[pairLine[p]] }, { nfEnd[pairCue[p]], fsEnd[pairLine[p]] } };
            for (int e = 0; e < 1; e++) {  // starts only (see above)
                double netflixTime = pairs[e][0], fansubTime = pairs[e][1];
                if (!isfinite(netflixTime) || !isfinite(fansubTime)) {
                    continue;
                }
                double P = NXFirstFrameAtOrAfter(netflixTime, frame, phase);
                double Q = NXFirstFrameAtOrAfter(fansubTime, frame, 0);
                long vote = lround((P - Q - phase) / frame);
                tally[@(vote)] = @(tally[@(vote)].unsignedIntegerValue + 1);
                ballots++;
            }
        }
        long best = 0, second = 0;
        NSUInteger bestVotes = 0, secondVotes = 0;
        for (NSNumber* key in tally) {
            NSUInteger votes = tally[key].unsignedIntegerValue;
            if (votes > bestVotes || (votes == bestVotes && labs(key.longValue) < labs(best))) {
                second = best;
                secondVotes = bestVotes;
                best = key.longValue;
                bestVotes = votes;
            } else if (votes > secondVotes) {
                second = key.longValue;
                secondVotes = votes;
            }
        }
        double snappedDelay = best * frame + phase;
        result.frames = best;
        result.votes = bestVotes;
        result.ballots = ballots;
        result.runnerUp = second;
        result.runnerUpVotes = secondVotes;
        if (bestVotes >= 5 && bestVotes * 10 >= ballots * 3 && bestVotes >= secondVotes * 2 &&
            fabs(snappedDelay - result.rawDelay) <= kMaxSnapShift) {
            result.delay = snappedDelay;
            result.snapped = YES;
        }
    }
    free(nf);
    free(nfEnd);
    free(fs);
    free(fsEnd);
    free(px);
    free(py);
    free(pairCue);
    free(pairLine);
    free(diffs);
    return result;
}
