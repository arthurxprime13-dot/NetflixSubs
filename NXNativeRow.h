//  A real "Fansub" row in Netflix's own Audio & Subtitles list. Needs the executable
//  patched by tools/patch_ipa.py; without that patch it stays off and says so in the log.

#import <Foundation/Foundation.h>

@protocol NXNativeRowHost <NSObject>
- (BOOL)hasFansub;
- (BOOL)trackOn;
- (NSString*)fansubTrackTitle;
- (void)setTrackOn:(BOOL)on;
- (void)panelImport;
@end

// Checks the running executable against NXNativeOffsets.h and connects the patched
// sites. NO (with a log line) on any mismatch; nothing is written then.
BOOL NXNativeRowInstall(id<NXNativeRowHost> (*host)(void));

// YES once the row has been put in one of Netflix's lists (it then handles the list's taps).
BOOL NXNativeRowShown(void);
