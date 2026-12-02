#import <Foundation/Foundation.h>

// Appends a line to Documents/NXSubs.log (and NSLog). The subtitle menu can share it.
void NXLog(NSString* format, ...) NS_FORMAT_FUNCTION(1, 2);
NSURL* NXLogURL(void);
