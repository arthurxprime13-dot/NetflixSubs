//  Netflix's manifest stream filter: logs which video streams it was shown, what it
//  answered and which variants AVPlayer got. With Full Quality on, a stream it rejects
//  is let through if its height passes the filter's own screen rule; otherwise every
//  hooked method returns the original's value.

#import <AVFoundation/AVFoundation.h>

// NSUserDefaults key of the Full Quality switch; off when unset.
extern NSString* const NXFullQualityKey;

// Hooks by class and selector name; a class or signature that doesn't match is
// reported in the log and left alone.
void NXQualityLogInstall(void);

// Logs the playlist variants of an item, once per item. Main thread.
void NXQualityLogItem(AVPlayerItem* item);
