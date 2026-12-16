//  Log AVPlayer playback errors and variants. Install Netflix stream filter
//  hooks only when Full Quality was explicitly enabled before launch.

#import <AVFoundation/AVFoundation.h>

// NSUserDefaults key of the Full Quality switch; off when unset.
extern NSString* const NXFullQualityKey;

// Hooks by class and selector name; a class or signature that doesn't match is
// reported in the log and left alone.
void NXQualityLogInstall(void);

// Monitor failures, requesting variants only for an opt-in diagnostics run.
void NXQualityLogItem(AVPlayerItem* item, BOOL requestVariants);

// Format playback codecs consistently for the stats panel and failure log.
NSString* NXFourCC(FourCharCode code);
