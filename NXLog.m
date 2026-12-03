#import "NXLog.h"

static const unsigned long long kMaxLogBytes = 512 * 1024;
static const unsigned long long kMaxTimingBytes = 2 * 1024 * 1024;

static NSURL* NXDocument(NSString* name) {
    NSString* docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    return [NSURL fileURLWithPath:[docs stringByAppendingPathComponent:name]];
}

NSURL* NXLogURL(void) {
    return NXDocument(@"NXSubs.log");
}

NSURL* NXTimingURL(void) {
    return NXDocument(@"NXSubs-timing.txt");
}

// Appends a stamped line; a file grown past its limit starts over.
static void NXAppend(NSURL* url, unsigned long long limit, NSString* message) {
    static dispatch_queue_t queue;
    static NSDateFormatter* stamp;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("nxsubs.log", DISPATCH_QUEUE_SERIAL);
        stamp = [NSDateFormatter new];
        stamp.dateFormat = @"HH:mm:ss.SSS";
    });
    NSDate* now = [NSDate date];
    dispatch_async(queue, ^{
        NSData* data = [[NSString stringWithFormat:@"%@ %@\n", [stamp stringFromDate:now], message]
            dataUsingEncoding:NSUTF8StringEncoding];
        NSNumber* size = nil;
        [url removeCachedResourceValueForKey:NSURLFileSizeKey];
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        if (size.unsignedLongLongValue > limit) {
            [NSFileManager.defaultManager removeItemAtURL:url error:nil];
        }
        NSFileHandle* handle = [NSFileHandle fileHandleForWritingToURL:url error:nil];
        if (!handle) {
            [data writeToURL:url atomically:NO];
            return;
        }
        [handle seekToEndOfFile];
        [handle writeData:data];
        [handle closeFile];
    });
}

void NXLog(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    NSString* message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[NXSubs] %@", message);
    NXAppend(NXLogURL(), kMaxLogBytes, message);
}

void NXTimingLog(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    NSString* message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NXAppend(NXTimingURL(), kMaxTimingBytes, message);
}
