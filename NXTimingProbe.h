//  Records Netflix's own stream timing in Documents/NXSubs-timing.txt, to compare with
//  a Blu-ray's cuts: the fragment table of each movie header (the sidx durations) and
//  the segment durations of the playlists given to AVPlayer. Only numbers and tag
//  counts are written, never URLs. Every hooked method behaves as before.

#import <AVFoundation/AVFoundation.h>

void NXTimingProbeInstall(void);

// Notes the playing item's exact duration, once per item. Main thread, called
// regularly; show and episode may be nil.
void NXTimingProbeItem(AVPlayerItem* item, NSString* show, NSString* episode);
