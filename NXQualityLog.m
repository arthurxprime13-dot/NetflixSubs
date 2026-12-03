#import "NXQualityLog.h"
#import "NXLog.h"
#import <CoreMedia/CoreMedia.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdlib.h>
#include <string.h>

// Class and selector names read from Netflix 26.7.0 (NFPlaylistGeneration, SVOD).
static const NSUInteger kMaxLines = 600;
// The height rule both filters apply in Netflix 26.7.0: stream height under 1.25 times
// the screen's native long side.
static const double kMaxHeightPerScreenSide = 1.25;

NSString* const NXFullQualityKey = @"NXSubsFullQuality";
static double sScreenLongSide;  // native pixels; 0 until read on the main thread

// Calls a no-argument getter only if it exists with the expected return type; "?" otherwise.
static NSString* NXValue(id object, NSString* name, char type) {
    SEL sel = NSSelectorFromString(name);
    Method method = object ? class_getInstanceMethod(object_getClass(object), sel) : NULL;
    if (!method) {
        return @"?";
    }
    char actual[8] = { 0 };
    method_getReturnType(method, actual, sizeof(actual));
    if (actual[0] != type) {
        return @"?";
    }
    switch (type) {
        case 'Q':
            return [NSString stringWithFormat:@"%llu", ((unsigned long long (*)(id, SEL))objc_msgSend)(object, sel)];
        case 'q':
            return [NSString stringWithFormat:@"%lld", ((long long (*)(id, SEL))objc_msgSend)(object, sel)];
        case '@': {
            id value = ((id (*)(id, SEL))objc_msgSend)(object, sel);
            return value ? [value description] : @"nil";
        }
        default:
            return @"?";
    }
}

static NSString* NXIvar(id object, const char* name, char type) {
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    const char* encoding = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (!encoding || encoding[0] != type) {
        return @"?";
    }
    const uint8_t* at = (const uint8_t*)(__bridge const void*)object + ivar_getOffset(ivar);
    if (type == 'B') {
        return *(const bool*)at ? @"yes" : @"no";
    }
    long long value;
    memcpy(&value, at, sizeof(value));
    return [NSString stringWithFormat:@"%lld", value];
}

// YES the first time a key is seen, up to the line budget.
static BOOL NXOnce(NSString* key) {
    static NSMutableSet* seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        seen = [NSMutableSet set];
    });
    @synchronized(seen) {
        if (seen.count >= kMaxLines || [seen containsObject:key]) {
            return NO;
        }
        [seen addObject:key];
        return YES;
    }
}

// NO when the height or the screen size can't be read: Netflix's answer then stands.
static BOOL NXFitsScreen(id stream) {
    SEL sel = NSSelectorFromString(@"videoHeight");
    Method method = stream ? class_getInstanceMethod(object_getClass(stream), sel) : NULL;
    if (!method || sScreenLongSide <= 0) {
        return NO;
    }
    char type[8] = { 0 };
    method_getReturnType(method, type, sizeof(type));
    if (type[0] != 'Q') {
        return NO;
    }
    unsigned long long height = ((unsigned long long (*)(id, SEL))objc_msgSend)(stream, sel);
    return height > 0 && height / sScreenLongSide < kMaxHeightPerScreenSide;
}

static void NXNoteStream(id filter, id stream, id manifest, BOOL allowed, BOOL lifted) {
    NSString* owner = NSStringFromClass(object_getClass(filter));
    if (NXOnce([NSString stringWithFormat:@"manifest %p %p", filter, manifest])) {
        NXLog(@"quality: %@ filtering manifest %p (movie %@); wifi %@, vmaf ceiling on %@, ceiling %@, force one HD %@ "
              @"from height %@, updated rule %@",
              owner, manifest, NXValue(filter, @"movieId", '@'), NXIvar(filter, "_wifi", 'B'),
              NXIvar(filter, "_restrictPhoneVideoByVmaf", 'B'), NXIvar(filter, "_restrictPhoneVideoMaximumVmaf", 'q'),
              NXIvar(filter, "_vmafFilteringForceOneHDStream", 'B'),
              NXIvar(filter, "_vmafFilteringHDStreamHeightConsideration", 'Q'),
              NXIvar(filter, "_useUpdatedVmafFilteringForceOneHDStream", 'B'));
    }
    NSString* line = [NSString stringWithFormat:@"height %@  bitrate %@  vmaf %@  %@  %@", NXValue(stream, @"videoHeight", 'Q'),
                                                NXValue(stream, @"nominalBitrate", 'Q'), NXValue(stream, @"vmaf", 'q'),
                                                NXValue(stream, @"streamProfileName", '@'),
                                                allowed ? @"allowed" : lifted ? @"REJECTED, let through by Full Quality" : @"REJECTED"];
    if (NXOnce([NSString stringWithFormat:@"stream %p %@", manifest, line])) {
        NXLog(@"quality: manifest %p  %@", manifest, line);
    }
}

// Both hooked methods take (id, SEL, id, id) or (id, SEL, id); the original is captured per class.
static BOOL NXSwap(Class cls, SEL sel, const char* signature, IMP (^make)(IMP original)) {
    unsigned int count = 0;
    Method* methods = class_copyMethodList(cls, &count);
    Method own = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) {
            own = methods[i];
        }
    }
    free(methods);
    if (!own) {
        return NO;
    }
    // Compare the encoding with its stack offsets removed.
    char found[32] = { 0 };
    size_t n = 0;
    for (const char* p = method_getTypeEncoding(own); p && *p && n < sizeof(found) - 1; p++) {
        if (*p < '0' || *p > '9') {
            found[n++] = *p;
        }
    }
    if (strcmp(found, signature) != 0) {
        NXLog(@"quality: %@ %@ has signature %s, expected %s; not hooked", NSStringFromClass(cls), NSStringFromSelector(sel),
              found, signature);
        return NO;
    }
    method_setImplementation(own, make(method_getImplementation(own)));
    return YES;
}

static BOOL NXHookFilter(NSString* name) {
    Class cls = NSClassFromString(name);
    if (!cls) {
        return NO;
    }
    SEL allowedSel = NSSelectorFromString(@"isVideoStreamAllowed:forFilteredManifest:");
    BOOL streams = NXSwap(cls, allowedSel, "B@:@@", ^IMP(IMP original) {
        return imp_implementationWithBlock(^BOOL(id self_, id stream, id manifest) {
            BOOL allowed = ((BOOL (*)(id, SEL, id, id))original)(self_, allowedSel, stream, manifest);
            BOOL lifted = !allowed && [NSUserDefaults.standardUserDefaults boolForKey:NXFullQualityKey] && NXFitsScreen(stream);
            NXNoteStream(self_, stream, manifest, allowed, lifted);
            return allowed || lifted;
        });
    });
    SEL capSel = NSSelectorFromString(@"videoBitrateCapForFilteredManifest:");
    BOOL cap = NXSwap(cls, capSel, "Q@:@", ^IMP(IMP original) {
        return imp_implementationWithBlock(^unsigned long long(id self_, id manifest) {
            unsigned long long value = ((unsigned long long (*)(id, SEL, id))original)(self_, capSel, manifest);
            if (NXOnce([NSString stringWithFormat:@"cap %p %llu", manifest, value])) {
                NXLog(@"quality: manifest %p  %@ video bitrate cap %llu (0 = none)", manifest, name, value);
            }
            return value;
        });
    });
    NXLog(@"quality: watching %@ (streams %@, bitrate cap %@)", name, streams ? @"yes" : @"no", cap ? @"yes" : @"no");
    return YES;
}

static void NXHookPending(NSMutableArray<NSString*>* pending, int attempt) {
    for (NSString* name in pending.copy) {
        if (NXHookFilter(name)) {
            [pending removeObject:name];
        }
    }
    if (!pending.count) {
        return;
    }
    if (attempt >= 5) {
        NXLog(@"quality: never found %@", [pending componentsJoinedByString:@", "]);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        NXHookPending(pending, attempt + 1);
    });
}

void NXQualityLogInstall(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        CGSize native = UIScreen.mainScreen.nativeBounds.size;
        sScreenLongSide = MAX(native.width, native.height);
        NXLog(@"quality: screen long side %.0f px, Full Quality %@", sScreenLongSide,
              [NSUserDefaults.standardUserDefaults boolForKey:NXFullQualityKey] ? @"on" : @"off");
    });
    NSMutableArray* pending = [@[ @"MediaController", @"_TtC4SVOD18SVODManifestFilter" ] mutableCopy];
    NXHookPending(pending, 0);
}

void NXQualityLogItem(AVPlayerItem* item) {
    static __weak AVPlayerItem* last;
    if (!item || item == last) {
        return;
    }
    last = item;
    if (![item.asset isKindOfClass:AVURLAsset.class]) {
        NXLog(@"quality: player item's asset is %@; no variant list", NSStringFromClass(item.asset.class));
        return;
    }
    AVURLAsset* asset = (AVURLAsset*)item.asset;
    [asset loadValuesAsynchronouslyForKeys:@[ @"variants" ] completionHandler:^{
        NSError* error = nil;
        if ([asset statusOfValueForKey:@"variants" error:&error] != AVKeyValueStatusLoaded) {
            NXLog(@"quality: variants not loaded: %@", error.localizedDescription ?: @"no reason given");
            return;
        }
        NSArray<AVAssetVariant*>* variants = asset.variants;
        NXLog(@"quality: item %p was given %lu variants", item, (unsigned long)variants.count);
        NSUInteger shown = 0;
        for (AVAssetVariant* variant in variants) {
            if (shown++ == 40) {
                NXLog(@"quality: item %p  (rest not listed)", item);
                break;
            }
            AVAssetVariantVideoAttributes* video = variant.videoAttributes;
            if (!video) {
                continue;
            }
            FourCharCode codec = video.codecTypes.firstObject.unsignedIntValue;
            char fourcc[5] = { (char)(codec >> 24), (char)(codec >> 16), (char)(codec >> 8), (char)codec, 0 };
            NXLog(@"quality: item %p  variant %.0fx%.0f  peak %.0f  average %.0f bit/s  %s", item, video.presentationSize.width,
                  video.presentationSize.height, variant.peakBitRate, variant.averageBitRate, codec ? fourcc : "?");
        }
    }];
}
