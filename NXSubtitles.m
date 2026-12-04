//  libass wrapper. See NXSubtitles.h.

#import "NXSubtitles.h"
#import "NXLog.h"
#include <ass/ass.h>

static void NXAssLog(int level, const char* fmt, va_list args, void* data) {
    if (level > 2) {
        return;  // errors and warnings only
    }
    char line[512];
    vsnprintf(line, sizeof(line), fmt, args);
    NXLog(@"libass: %s", line);
}

// A frame to render: its size in pixels, and how far the video picture reaches
// beyond each side of it (libass margins; negative where the picture is cut off).
typedef struct {
    int w, h;
    int left, top, right, bottom;
} NXCanvas;

static NXCanvas NXCanvasFor(CGSize pixels, CGRect picture) {
    NXCanvas c = { (int)pixels.width, (int)pixels.height, 0, 0, 0, 0 };
    c.left = (int)lround(CGRectGetMinX(picture));
    c.top = (int)lround(CGRectGetMinY(picture));
    c.right = c.w - (int)lround(CGRectGetMaxX(picture));
    c.bottom = c.h - (int)lround(CGRectGetMaxY(picture));
    return c;
}

static BOOL NXSameCanvas(NXCanvas a, NXCanvas b) {
    return a.w == b.w && a.h == b.h && a.left == b.left && a.top == b.top && a.right == b.right && a.bottom == b.bottom;
}

typedef struct {
    long long ms;
    NXCanvas canvas;
    BOOL valid;
    CGImageRef image;  // NULL = nothing on screen at that time
    unsigned long age;
} NXFrameSlot;

static const int kSlots = 6;
static void* kRenderQueueKey = &kRenderQueueKey;

@implementation NXSubtitles {
    ASS_Library* _library;
    ASS_Renderer* _renderer;
    ASS_Track* _track;
    // Worker (render queue) only.
    NXCanvas _frame;
    CGImageRef _last;  // the worker's previous picture, reused when libass reports no change
    BOOL _lastValid;
    // Shared, under @synchronized(self).
    dispatch_queue_t _renderQueue;
    BOOL _closed;
    BOOL _working, _wantNow, _wantNext;
    long long _nowMs, _nextMs;
    NXCanvas _want;
    CGSize _wantStorage;
    NXFrameSlot _slots[6];
    unsigned long _age;
    double _renderMs, _slowestMs, _slowestLibassMs, _slowestAt;
}

+ (NSURL*)fontsFolder {
    NSURL* support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask].firstObject;
    NSURL* fonts = [support URLByAppendingPathComponent:@"NXSubs/Fonts" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:fonts withIntermediateDirectories:YES attributes:nil error:nil];
    return fonts;
}

- (void)dealloc {
    [self unload];
}

- (BOOL)loaded {
    return _track != NULL && !_closed;
}

- (void)unload {
    @synchronized(self) {
        _closed = YES;
        _wantNow = _wantNext = NO;
        for (int i = 0; i < kSlots; i++) {
            if (_slots[i].image) {
                CGImageRelease(_slots[i].image);
            }
            _slots[i] = (NXFrameSlot){ 0 };
        }
    }
    // Wait for a render in progress (unless this is the render queue itself).
    if (_renderQueue && dispatch_get_specific(kRenderQueueKey) != (__bridge void*)self) {
        dispatch_sync(_renderQueue, ^{
        });
    }
    if (_track) {
        ass_free_track(_track);
        _track = NULL;
    }
    if (_renderer) {
        ass_renderer_done(_renderer);
        _renderer = NULL;
    }
    if (_library) {
        ass_library_done(_library);
        _library = NULL;
    }
    if (_last) {
        CGImageRelease(_last);
        _last = NULL;
    }
    _lastValid = NO;
    _name = nil;
    _frame = (NXCanvas){ 0 };
}

#pragma mark Loading

- (BOOL)loadURL:(NSURL*)url error:(NSString**)error {
    BOOL access = [url startAccessingSecurityScopedResource];
    NSData* data = [NSData dataWithContentsOfURL:url];
    if (access) {
        [url stopAccessingSecurityScopedResource];
    }
    if (!data.length) {
        if (error) *error = @"The file is empty or could not be read.";
        return NO;
    }
    NSString* ext = url.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"srt"] || [ext isEqualToString:@"vtt"]) {
        NSString* text = [self decode:data];
        if (!text) {
            if (error) *error = @"The file is not readable text.";
            return NO;
        }
        data = [[self assFromCues:text vtt:[ext isEqualToString:@"vtt"]] dataUsingEncoding:NSUTF8StringEncoding];
    }

    [self unload];
    _library = ass_library_init();
    ass_set_message_cb(_library, NXAssLog, NULL);
    ass_set_extract_fonts(_library, 1);  // fonts embedded in the .ass [Fonts] section
    ass_set_fonts_dir(_library, [NXSubtitles fontsFolder].path.fileSystemRepresentation);
    _renderer = ass_renderer_init(_library);
    if (!_renderer) {
        [self unload];
        if (error) *error = @"libass could not start.";
        return NO;
    }
    // With the picture cut off (zoomed past the screen), dialogue stays on the screen
    // while signs stay with the picture, as in mpv.
    ass_set_use_margins(_renderer, 1);
    // System fonts through Core Text, plus the fonts folder above.
    ass_set_fonts(_renderer, NULL, "Helvetica Neue", ASS_FONTPROVIDER_AUTODETECT, NULL, 1);

    NSMutableData* buffer = [data mutableCopy];
    _track = ass_read_memory(_library, buffer.mutableBytes, buffer.length, NULL);
    if (!_track || _track->n_events == 0) {
        [self unload];
        if (error) *error = @"No subtitle lines were found in the file.";
        return NO;
    }
    _name = url.lastPathComponent;
    @synchronized(self) {
        _closed = NO;
    }
    NXLog(@"loaded %@: %d lines, %d styles, PlayRes %dx%d", _name, _track->n_events, _track->n_styles,
          _track->PlayResX, _track->PlayResY);
    return YES;
}

- (NSString*)decode:(NSData*)data {
    NSString* text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data encoding:NSUTF16StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data encoding:NSWindowsCP1252StringEncoding];
    return text;
}

// SRT / WebVTT -> a minimal ASS script with one clean, outlined style.
- (NSString*)assFromCues:(NSString*)text vtt:(BOOL)vtt {
    NSMutableString* ass = [NSMutableString stringWithString:
        @"[Script Info]\nScriptType: v4.00+\nPlayResX: 1920\nPlayResY: 1080\nScaledBorderAndShadow: yes\n\n"
        @"[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, "
        @"BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, "
        @"Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n"
        @"Style: Default,Helvetica Neue,72,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,"
        @"4,1,2,120,120,60,1\n\n"
        @"[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"];
    text = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    text = [text stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSRegularExpression* timing = [NSRegularExpression
        regularExpressionWithPattern:@"((?:\\d+:)?\\d{1,2}:\\d{2}[,.]\\d{1,3})\\s*-->\\s*((?:\\d+:)?\\d{1,2}:\\d{2}[,.]\\d{1,3})"
                             options:0
                               error:nil];
    for (NSString* block in [text componentsSeparatedByString:@"\n\n"]) {
        NSArray<NSString*>* lines = [block componentsSeparatedByString:@"\n"];
        NSInteger timingLine = -1;
        NSTextCheckingResult* match = nil;
        for (NSInteger i = 0; i < (NSInteger)lines.count; i++) {
            match = [timing firstMatchInString:lines[i] options:0 range:NSMakeRange(0, lines[i].length)];
            if (match) {
                timingLine = i;
                break;
            }
        }
        if (timingLine < 0 || timingLine + 1 >= (NSInteger)lines.count) {
            continue;
        }
        NSString* start = [lines[timingLine] substringWithRange:[match rangeAtIndex:1]];
        NSString* end = [lines[timingLine] substringWithRange:[match rangeAtIndex:2]];
        NSArray* body = [lines subarrayWithRange:NSMakeRange(timingLine + 1, lines.count - timingLine - 1)];
        NSString* line = [self assText:[body componentsJoinedByString:@"\\N"]];
        if (line.length) {
            [ass appendFormat:@"Dialogue: 0,%@,%@,Default,,0,0,0,,%@\n", [self assTime:start], [self assTime:end], line];
        }
    }
    return ass;
}

- (NSString*)assTime:(NSString*)t {
    t = [t stringByReplacingOccurrencesOfString:@"," withString:@"."];
    NSArray<NSString*>* parts = [t componentsSeparatedByString:@":"];
    double h = 0, m = 0, s = 0;
    if (parts.count == 3) {
        h = parts[0].doubleValue;
        m = parts[1].doubleValue;
        s = parts[2].doubleValue;
    } else if (parts.count == 2) {
        m = parts[0].doubleValue;
        s = parts[1].doubleValue;
    }
    long cs = lround((h * 3600 + m * 60 + s) * 100);
    return [NSString stringWithFormat:@"%ld:%02ld:%02ld.%02ld", cs / 360000, (cs / 6000) % 60, (cs / 100) % 60, cs % 100];
}

// Basic HTML-ish tags to ASS override tags; anything else is dropped.
- (NSString*)assText:(NSString*)s {
    NSDictionary* tags = @{
        @"<i>" : @"{\\i1}", @"</i>" : @"{\\i0}", @"<b>" : @"{\\b1}", @"</b>" : @"{\\b0}",
        @"<u>" : @"{\\u1}", @"</u>" : @"{\\u0}",
    };
    for (NSString* tag in tags) {
        s = [s stringByReplacingOccurrencesOfString:tag withString:tags[tag] options:NSCaseInsensitiveSearch range:NSMakeRange(0, s.length)];
    }
    NSRegularExpression* other = [NSRegularExpression regularExpressionWithPattern:@"<[^>]*>" options:0 error:nil];
    s = [other stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

#pragma mark Timing and stats

- (int)lineCount {
    return _track ? _track->n_events : 0;
}

- (CGSize)playRes {
    return _track ? CGSizeMake(_track->PlayResX, _track->PlayResY) : CGSizeZero;
}

- (double)lastLineEnd {
    long long end = 0;
    for (int i = 0; _track && i < _track->n_events; i++) {
        end = MAX(end, _track->events[i].Start + _track->events[i].Duration);
    }
    return end / 1000.0;
}

- (NSArray<NSValue*>*)dialogueTimes {
    if (!_track) {
        return @[];
    }
    NSRegularExpression* notSpeech =
        [NSRegularExpression regularExpressionWithPattern:@"sign|song|kara|lyric|\\bop\\b|\\bed\\b|opening|ending|title|note|insert|logo|eyecatch|preview"
                                                  options:NSRegularExpressionCaseInsensitive
                                                    error:nil];
    NSMutableDictionary<NSNumber*, NSValue*>* byStart = [NSMutableDictionary dictionary];
    for (int i = 0; i < _track->n_events; i++) {
        ASS_Event* e = &_track->events[i];
        if (!e->Text || e->Duration <= 0 || e->Duration > 15000) {
            continue;
        }
        NSString* text = [NSString stringWithUTF8String:e->Text] ?: @"";
        if ([text containsString:@"\\pos("] || [text containsString:@"\\move("] || [text containsString:@"\\k"]) {
            continue;  // signs and karaoke
        }
        if (e->Style >= 0 && e->Style < _track->n_styles && _track->styles[e->Style].Name) {
            NSString* style = [NSString stringWithUTF8String:_track->styles[e->Style].Name] ?: @"";
            if ([notSpeech firstMatchInString:style options:0 range:NSMakeRange(0, style.length)]) {
                continue;
            }
        }
        NSNumber* key = @(e->Start);
        if (!byStart[key]) {
            byStart[key] = [NSValue valueWithCGPoint:CGPointMake(e->Start / 1000.0, (e->Start + e->Duration) / 1000.0)];
        }
    }
    return [byStart.allValues sortedArrayUsingComparator:^NSComparisonResult(NSValue* a, NSValue* b) {
        return a.CGPointValue.x < b.CGPointValue.x ? NSOrderedAscending : NSOrderedDescending;
    }];
}

- (NSDictionary*)eventStartingNear:(double)seconds within:(double)window {
    if (!_track) {
        return nil;
    }
    NSRegularExpression* tags = [NSRegularExpression regularExpressionWithPattern:@"\\{[^}]*\\}" options:0 error:nil];
    NSDictionary* best = nil;
    double bestScore = INFINITY;
    for (int i = 0; i < _track->n_events; i++) {
        ASS_Event* e = &_track->events[i];
        double start = e->Start / 1000.0;
        double distance = fabs(start - seconds);
        if (distance > window || !e->Text) {
            continue;
        }
        NSString* text = [NSString stringWithUTF8String:e->Text] ?: @"";
        NSString* style = e->Style >= 0 && e->Style < _track->n_styles && _track->styles[e->Style].Name
                              ? [NSString stringWithUTF8String:_track->styles[e->Style].Name] ?: @""
                              : @"";
        BOOL sign = [text containsString:@"\\pos("] || [text containsString:@"\\move("] ||
                    [style rangeOfString:@"sign" options:NSCaseInsensitiveSearch].location != NSNotFound;
        NSString* plain = [tags stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@""];
        plain = [[plain stringByReplacingOccurrencesOfString:@"\\N" withString:@" "]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        BOOL drawing = [plain hasPrefix:@"m "];  // a vector shape, not words
        // Prefer signs (1 s head start), then events with words over shapes.
        double score = distance - (sign ? 1.0 : 0) + (drawing ? 0.5 : 0);
        if (score < bestScore) {
            bestScore = score;
            NSString* label = drawing ? @"a sign" : (plain.length > 32 ? [[plain substringToIndex:31] stringByAppendingString:@"…"] : plain);
            best = @{ @"start" : @(start), @"label" : label.length ? label : @"a sign", @"sign" : @(sign) };
        }
    }
    return best;
}

#pragma mark Rendering
//
// All libass work runs on one serial queue, so a heavy sign or a full-screen mask never
// stalls the main thread (Netflix's scrubber, gestures, the video layer). The main
// thread asks for frames; the worker renders the newest request first, keeps the last
// few pictures, and calls onFrameReady so the caller can show it at once.


static inline unsigned NXDiv255(unsigned x) {  // x / 255, rounded, for x <= 255 * 255
    x += 128;
    return (x + (x >> 8)) >> 8;
}

static void NXFreeBuffer(void* info, const void* data, size_t size) {
    free((void*)data);
}

- (dispatch_queue_t)renderQueue {
    @synchronized(self) {
        if (!_renderQueue) {
            _renderQueue = dispatch_queue_create("nxsubs.render", dispatch_queue_attr_make_with_qos_class(
                                                                       DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
            dispatch_queue_set_specific(_renderQueue, kRenderQueueKey, (__bridge void*)self, NULL);
        }
        return _renderQueue;
    }
}

// Worker only. A retained picture of the frame (NULL when nothing shows).
- (CGImageRef)renderFrameMs:(long long)ms canvas:(NXCanvas)canvas storage:(CGSize)storage CF_RETURNS_RETAINED {
    int w = canvas.w, h = canvas.h;
    BOOL resized = !NXSameCanvas(_frame, canvas);
    if (resized) {
        _frame = canvas;
        ass_set_frame_size(_renderer, w, h);
        ass_set_margins(_renderer, canvas.top, canvas.bottom, canvas.left, canvas.right);
        if (storage.width > 0 && storage.height > 0) {
            ass_set_storage_size(_renderer, (int)storage.width, (int)storage.height);
        }
    }
    int change = 0;
    CFTimeInterval began = CACurrentMediaTime();
    ASS_Image* images = ass_render_frame(_renderer, _track, ms, &change);
    CFTimeInterval rendered = CACurrentMediaTime();
    if (!change && !resized && _lastValid) {
        return _last ? CGImageRetain(_last) : NULL;  // same picture as the frame before
    }
    CGImageRef image = NULL;
    if (images) {
        // Blend libass's alpha bitmaps into a premultiplied BGRA buffer.
        size_t stride = (size_t)w * 4;
        size_t size = (size_t)h * stride;
        uint8_t* buffer = calloc(1, size);
        if (buffer) {
            for (ASS_Image* img = images; img; img = img->next) {
                if (img->w <= 0 || img->h <= 0) {
                    continue;
                }
                uint32_t color = img->color;
                unsigned r = color >> 24, g = (color >> 16) & 0xFF, b = (color >> 8) & 0xFF;
                unsigned opacity = 255 - (color & 0xFF);
                if (!opacity) {
                    continue;
                }
                int x0 = MAX(0, -img->dst_x), x1 = MIN(img->w, w - img->dst_x);
                int y0 = MAX(0, -img->dst_y), y1 = MIN(img->h, h - img->dst_y);
                for (int y = y0; y < y1; y++) {
                    const uint8_t* src = img->bitmap + (size_t)y * img->stride;
                    uint8_t* p = buffer + (size_t)(img->dst_y + y) * stride + (size_t)(img->dst_x + x0) * 4;
                    for (int x = x0; x < x1; x++, p += 4) {
                        unsigned k = src[x];
                        if (!k) {
                            continue;
                        }
                        if (opacity != 255) {
                            k = NXDiv255(k * opacity);
                        }
                        if (k == 255) {  // fully covered: the colour itself
                            p[0] = (uint8_t)b;
                            p[1] = (uint8_t)g;
                            p[2] = (uint8_t)r;
                            p[3] = 255;
                            continue;
                        }
                        unsigned inv = 255 - k;  // B, G, R, A (premultiplied)
                        p[0] = (uint8_t)NXDiv255(b * k + p[0] * inv);
                        p[1] = (uint8_t)NXDiv255(g * k + p[1] * inv);
                        p[2] = (uint8_t)NXDiv255(r * k + p[2] * inv);
                        p[3] = (uint8_t)(k + NXDiv255(p[3] * inv));
                    }
                }
            }
            // The buffer becomes the image's memory (no copy); freed with the image.
            CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, buffer, size, NXFreeBuffer);
            if (provider) {
                CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
                image = CGImageCreate(w, h, 8, 32, stride, space,
                                      kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little, provider, NULL, NO,
                                      kCGRenderingIntentDefault);
                CGColorSpaceRelease(space);
                CGDataProviderRelease(provider);
            } else {
                free(buffer);
            }
        }
    }
    CFTimeInterval done = CACurrentMediaTime();
    double libassMs = (rendered - began) * 1000, totalMs = (done - began) * 1000;
    @synchronized(self) {
        _renderMs = totalMs;
        if (totalMs > _slowestMs) {
            _slowestMs = totalMs;
            _slowestLibassMs = libassMs;
            _slowestAt = ms / 1000.0;
        }
    }
    if (_last) {
        CGImageRelease(_last);
    }
    _last = image ? CGImageRetain(image) : NULL;
    _lastValid = YES;
    return image;
}

// Under @synchronized(self). The slot holding this frame, or -1.
- (int)slotFor:(long long)ms canvas:(NXCanvas)canvas {
    for (int i = 0; i < kSlots; i++) {
        if (_slots[i].valid && _slots[i].ms == ms && NXSameCanvas(_slots[i].canvas, canvas)) {
            return i;
        }
    }
    return -1;
}

// Worker: takes requests until none is left; the newest "now" request goes first.
- (void)drainRequests {
    while (YES) {
        long long ms;
        NXCanvas canvas;
        CGSize storage;
        BOOL now;
        @synchronized(self) {
            if (_closed || !_track) {
                _wantNow = _wantNext = NO;
                _working = NO;
                return;
            }
            if (_wantNow) {
                now = YES;
                ms = _nowMs;
                _wantNow = NO;
            } else if (_wantNext) {
                now = NO;
                ms = _nextMs;
                _wantNext = NO;
            } else {
                _working = NO;
                return;
            }
            canvas = _want;
            storage = _wantStorage;
            if ([self slotFor:ms canvas:canvas] >= 0) {
                continue;  // already there
            }
        }
        CGImageRef image = [self renderFrameMs:ms canvas:canvas storage:storage];
        void (^ready)(void) = nil;
        @synchronized(self) {
            if (_closed) {  // unloaded while this was drawn: the slots are already empty
                CGImageRelease(image);
                _working = NO;
                return;
            }
            int oldest = 0;
            for (int i = 0; i < kSlots; i++) {
                if (!_slots[i].valid) {
                    oldest = i;
                    break;
                }
                if (_slots[i].age < _slots[oldest].age) {
                    oldest = i;
                }
            }
            if (_slots[oldest].image) {
                CGImageRelease(_slots[oldest].image);
            }
            _slots[oldest] = (NXFrameSlot){ ms, canvas, YES, image, ++_age };
            ready = now ? self.onFrameReady : nil;
        }
        if (ready) {
            dispatch_async(dispatch_get_main_queue(), ready);
        }
    }
}

- (void)request:(long long)ms now:(BOOL)now canvas:(NXCanvas)canvas {
    BOOL start = NO;
    @synchronized(self) {
        if (_closed || !_track) {
            return;
        }
        _want = canvas;
        _wantStorage = self.videoSize;
        if ([self slotFor:ms canvas:canvas] >= 0) {
            return;
        }
        if (now) {
            _wantNow = YES;  // replaces an older one still waiting: only the newest matters
            _nowMs = ms;
        } else {
            _wantNext = YES;
            _nextMs = ms;
        }
        if (!_working) {
            _working = YES;
            start = YES;
        }
    }
    if (start) {
        __weak NXSubtitles* weakSelf = self;
        dispatch_async([self renderQueue], ^{
            [weakSelf drainRequests];
        });
    }
}

static long long NXMs(double seconds) {
    return isfinite(seconds) ? (long long)llround(seconds * 1000) : LLONG_MIN;
}

- (CGImageRef)copyImageAt:(double)seconds pixels:(CGSize)pixels picture:(CGRect)picture ready:(BOOL*)ready {
    *ready = NO;
    long long ms = NXMs(seconds);
    if (!_track || _closed || ms == LLONG_MIN || pixels.width < 2 || pixels.height < 2) {
        return NULL;
    }
    NXCanvas canvas = NXCanvasFor(pixels, picture);
    @synchronized(self) {
        int slot = [self slotFor:ms canvas:canvas];
        if (slot >= 0) {
            *ready = YES;
            _slots[slot].age = ++_age;
            return _slots[slot].image ? CGImageRetain(_slots[slot].image) : NULL;
        }
    }
    [self request:ms now:YES canvas:canvas];
    return NULL;
}

- (void)prepareImageAt:(double)seconds pixels:(CGSize)pixels picture:(CGRect)picture {
    long long ms = NXMs(seconds);
    if (ms == LLONG_MIN || pixels.width < 2 || pixels.height < 2) {
        return;
    }
    [self request:ms now:NO canvas:NXCanvasFor(pixels, picture)];
}

- (double)renderMs {
    @synchronized(self) {
        return _renderMs;
    }
}

- (NSString*)takeSlowestRender {
    @synchronized(self) {
        if (_slowestMs <= 0) {
            return nil;
        }
        NSString* text = [NSString stringWithFormat:@"%.1f ms (libass %.1f ms, blending %.1f ms) at %.3f s in the file",
                                                    _slowestMs, _slowestLibassMs, _slowestMs - _slowestLibassMs, _slowestAt];
        _slowestMs = 0;
        return text;
    }
}

@end
