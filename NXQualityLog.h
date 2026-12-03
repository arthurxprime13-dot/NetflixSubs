//  Read-only diagnostics for "why this resolution": which video streams Netflix's
//  manifest filter was shown and what it answered, and which variants AVPlayer got.
//  Nothing is changed; every hooked method returns the original's value.

#import <AVFoundation/AVFoundation.h>

// Hooks by class and selector name; a class or signature that doesn't match is
// reported in the log and left alone.
void NXQualityLogInstall(void);

// Logs the playlist variants of an item, once per item. Main thread.
void NXQualityLogItem(AVPlayerItem* item);
