//  Log AVPlayer playback errors and variants. Install Netflix stream filter
//  hooks only when Full Quality was explicitly enabled before launch.

#import <AVFoundation/AVFoundation.h>

// NSUserDefaults key of the Full Quality switch; off when unset.
extern NSString* const NXFullQualityKey;

// Hooks by class and selector name; a class or signature that doesn't match is
// reported in the log and left alone.
void NXQualityLogInstall(void);

// Logs the playlist variants of an item, once per item. Main thread.
void NXQualityLogItem(AVPlayerItem* item);
