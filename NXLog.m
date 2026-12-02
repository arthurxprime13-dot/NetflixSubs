#import "NXLog.h"

static const unsigned long long kMaxLogBytes = 512 * 1024;

NSURL* NXLogURL(void) {
    NSString* docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    return [NSURL fileURLWithPath:[docs stringByAppendingPathComponent:@"NXSubs.log"]];
}

void NXLog(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    NSString* message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[NXSubs] %@", message);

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
        NSURL* url = NXLogURL();
        NSData* data = [[NSString stringWithFormat:@"%@ %@\n", [stamp stringFromDate:now], message]
            dataUsingEncoding:NSUTF8StringEncoding];
        NSNumber* size = nil;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        if (size.unsignedLongLongValue > kMaxLogBytes) {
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
