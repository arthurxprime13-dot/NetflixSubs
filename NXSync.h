//  Timing match between Netflix's own subtitles and a fansub file.
//
//  Netflix's cue times (collected while it plays) are lined up against the fansub's
//  spoken lines. The result maps player time to fansub time:
//      fansub time = player time * rate - delay
//  rate is 1 unless the cues span 5+ minutes and show a steady drift (a release
//  running at a slightly different speed).
//
//  Fansub files are frame-timed (Aegisub puts a line's start and end between two
//  frames), and Netflix's video runs on its own frame grid, so the true delay is a
//  whole number of frames (plus the grid's phase). Each matched start votes for the
//  frame difference it shows; a clear winner gives a frame-exact delay.

#import <UIKit/UIKit.h>

@interface NXSyncResult : NSObject
@property (nonatomic) double delay;       // seconds: + shows lines later
@property (nonatomic) double rate;        // 1 = no drift
@property (nonatomic) NSUInteger cues;    // Netflix lines heard
@property (nonatomic) NSUInteger matched; // of those, lined up with a fansub line
@property (nonatomic) double spread;      // median distance of matched lines after the fit (s)
@property (nonatomic) BOOL confident;     // enough lines matched, closely enough, to apply
@property (nonatomic) double rawDelay;    // the delay before snapping to frames
@property (nonatomic) BOOL snapped;       // delay is a whole number of frames (+ grid phase)
@property (nonatomic) long frames;        // that number
@property (nonatomic) NSUInteger votes;   // starts and ends that voted for it
@property (nonatomic) NSUInteger ballots; // starts and ends that voted at all
@property (nonatomic) long runnerUp;      // the next most voted frame count
@property (nonatomic) NSUInteger runnerUpVotes;
- (NSString*)summary;
@end

// netflix: player times of Netflix's cues (CGPoint x = start, y = end).
// fansub: the file's spoken lines, sorted by start (NXSubtitles -dialogueTimes).
// frame: the video's frame duration (s); phase: where Netflix's frames sit on that
// grid, in (-frame/2, frame/2] (0 when unknown; other values are folded into it).
NXSyncResult* NXMatchTimings(NSArray<NSValue*>* netflix, NSArray<NSValue*>* fansub, double frame, double phase);

// The first frame time at or after t on the grid (frame, phase): the frame on which
// something starting (or ending) at t first shows (or is gone).
double NXFirstFrameAtOrAfter(double t, double frame, double phase);

// The frame showing at time t (the last frame time at or before t).
double NXFrameShowingAt(double t, double frame, double phase);
