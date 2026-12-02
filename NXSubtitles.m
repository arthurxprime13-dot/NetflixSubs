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

@implementation NXSubtitles {
    ASS_Library* _library;
    ASS_Renderer* _renderer;
    ASS_Track* _track;
    CGSize _framePixels;
    CGImageRef _last;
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
    return _track != NULL;
}

- (void)unload {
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
    _name = nil;
    _framePixels = CGSizeZero;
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

- (CGImageRef)copyImageAt:(double)seconds pixels:(CGSize)pixels changed:(BOOL*)changed {
    *changed = NO;
    if (!_track || pixels.width < 2 || pixels.height < 2) {
        return NULL;
    }
    int w = (int)pixels.width;
    int h = (int)pixels.height;
    BOOL resized = !CGSizeEqualToSize(_framePixels, CGSizeMake(w, h));
    if (resized) {
        _framePixels = CGSizeMake(w, h);
        ass_set_frame_size(_renderer, w, h);
        if (self.videoSize.width > 0 && self.videoSize.height > 0) {
            ass_set_storage_size(_renderer, (int)self.videoSize.width, (int)self.videoSize.height);
        }
    }
    int change = 0;
    long long ms = (long long)llround(seconds * 1000);
    CFTimeInterval began = CACurrentMediaTime();
    ASS_Image* images = ass_render_frame(_renderer, _track, ms, &change);
    if (change || resized) {
        _renderMs = (CACurrentMediaTime() - began) * 1000;
    }
    if (!change && !resized) {
        return _last ? CGImageRetain(_last) : NULL;  // same picture as last time
    }
    *changed = YES;
    if (_last) {
        CGImageRelease(_last);
        _last = NULL;
    }
    if (!images) {
        return NULL;  // nothing on screen
    }

    // Blend libass's alpha bitmaps into a premultiplied BGRA buffer.
    size_t stride = (size_t)w * 4;
    uint8_t* buffer = calloc((size_t)h, stride);
    if (!buffer) {
        return NULL;
    }
    for (ASS_Image* img = images; img; img = img->next) {
        if (img->w <= 0 || img->h <= 0) {
            continue;
        }
        uint32_t color = img->color;
        unsigned r = color >> 24, g = (color >> 16) & 0xFF, b = (color >> 8) & 0xFF;
        unsigned opacity = 255 - (color & 0xFF);
        for (int y = 0; y < img->h; y++) {
            int dy = img->dst_y + y;
            if (dy < 0 || dy >= h) continue;
            const uint8_t* src = img->bitmap + (size_t)y * img->stride;
            uint8_t* dst = buffer + (size_t)dy * stride;
            for (int x = 0; x < img->w; x++) {
                int dx = img->dst_x + x;
                if (dx < 0 || dx >= w) continue;
                unsigned k = src[x] * opacity / 255;  // coverage of this pixel
                if (!k) continue;
                uint8_t* p = dst + (size_t)dx * 4;  // B, G, R, A (premultiplied)
                unsigned inv = 255 - k;
                p[0] = (uint8_t)((b * k + p[0] * inv) / 255);
                p[1] = (uint8_t)((g * k + p[1] * inv) / 255);
                p[2] = (uint8_t)((r * k + p[2] * inv) / 255);
                p[3] = (uint8_t)(k + p[3] * inv / 255);
            }
        }
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buffer, w, h, 8, stride, space,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGImageRef image = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
    if (ctx) CGContextRelease(ctx);
    CGColorSpaceRelease(space);
    free(buffer);
    if (image) {
        _last = CGImageRetain(image);
    }
    return image;
}

@end
