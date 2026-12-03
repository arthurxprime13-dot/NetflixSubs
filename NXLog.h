#import <Foundation/Foundation.h>

// Appends a line to Documents/NXSubs.log (and NSLog). The subtitle menu can share it.
void NXLog(NSString* format, ...) NS_FORMAT_FUNCTION(1, 2);
NSURL* NXLogURL(void);

// The timing probe's own file, Documents/NXSubs-timing.txt: long tables that would
// push the debug log past its limit. Shared along with the log.
void NXTimingLog(NSString* format, ...) NS_FORMAT_FUNCTION(1, 2);
NSURL* NXTimingURL(void);
