#import "NXQualityLog.h"
#import "NXHook.h"
#import "NXLog.h"
#import <CoreMedia/CoreMedia.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdlib.h>
#include <string.h>

// Class and selector names read from Netflix 26.7.0 (NFPlaylistGeneration, SVOD).
static const NSUInteger kMaxLines = 600;    // per manifest: a new manifest starts a new budget
// The height rule both filters apply in Netflix 26.7.0: stream height under 1.25 times
// the screen's native long side.
static const double kMaxHeightPerScreenSide = 1.25;

// Require a fresh opt-in after the 26.9 playback failure. Keep the old
// preference intact for installations that go back to the previous build.
NSString* const NXFullQualityKey = @"NXSubsFullQualityV2";
static double sScreenLongSide;  // native pixels; 0 until read on the main thread
static int32_t sLifted;          // streams Full Quality let through since launch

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

static NSMutableSet* sSeen;       // log lines already written (dedupe), this manifest's budget
static NSMutableSet* sManifests;  // manifest addresses seen
static BOOL sBudgetWarned;

static void NXSetUpOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sSeen = [NSMutableSet set];
        sManifests = [NSMutableSet set];
    });
}

// A manifest not seen before starts a new line budget.
static void NXBeginManifest(id manifest) {
    NXSetUpOnce();
    NSValue* key = [NSValue valueWithPointer:(__bridge const void*)manifest];
    @synchronized(sSeen) {
        if ([sManifests containsObject:key]) {
            return;
        }
        if (sManifests.count >= 200) {
            [sManifests removeAllObjects];
        }
        [sManifests addObject:key];
        [sSeen removeAllObjects];
        sBudgetWarned = NO;
    }
}

// YES the first time a key is seen, up to the line budget; says once when the budget runs out.
static BOOL NXOnce(NSString* key) {
    NXSetUpOnce();
    @synchronized(sSeen) {
        if ([sSeen containsObject:key]) {
            return NO;
        }
        if (sSeen.count >= kMaxLines) {
            if (!sBudgetWarned) {
                sBudgetWarned = YES;
                NXLog(@"quality: %lu lines logged for this manifest; the rest of it is not logged",
                      (unsigned long)kMaxLines);
            }
            return NO;
        }
        [sSeen addObject:key];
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
    NXBeginManifest(manifest);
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

static BOOL NXHookFilter(NSString* name) {
    Class cls = NSClassFromString(name);
    if (!cls) {
        return NO;
    }
    SEL allowedSel = NSSelectorFromString(@"isVideoStreamAllowed:forFilteredManifest:");
    __block BOOL called = NO;  // the first call is logged: proof the hook is reached
    BOOL streams = NXSwapMethod(cls, allowedSel, "B@:@@", ^IMP(IMP original) {
        return imp_implementationWithBlock(^BOOL(id self_, id stream, id manifest) {
            if (!called) {
                called = YES;
                NXLog(@"quality: %@ checked its first stream (the hook is reached)", name);
            }
            BOOL allowed = ((BOOL (*)(id, SEL, id, id))original)(self_, allowedSel, stream, manifest);
            BOOL lifted = !allowed && [NSUserDefaults.standardUserDefaults boolForKey:NXFullQualityKey] && NXFitsScreen(stream);
            if (lifted) {
                __atomic_add_fetch(&sLifted, 1, __ATOMIC_RELAXED);
            }
            NXNoteStream(self_, stream, manifest, allowed, lifted);
            return allowed || lifted;
        });
    });
    SEL capSel = NSSelectorFromString(@"videoBitrateCapForFilteredManifest:");
    BOOL cap = NXSwapMethod(cls, capSel, "Q@:@", ^IMP(IMP original) {
        return imp_implementationWithBlock(^unsigned long long(id self_, id manifest) {
            unsigned long long value = ((unsigned long long (*)(id, SEL, id))original)(self_, capSel, manifest);
            NXBeginManifest(manifest);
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

// The counter spans all titles this launch. It cannot identify the playing stream.
static NSString* NXFullQualityNote(void) {
    int32_t lifted = __atomic_load_n(&sLifted, __ATOMIC_RELAXED);
    return [NSString stringWithFormat:@" (Full Quality setting %@, %d overrides since launch)",
            [NSUserDefaults.standardUserDefaults boolForKey:NXFullQualityKey] ? @"on" : @"off", lifted];
}

NSString* NXFourCC(FourCharCode code) {
    char text[5] = { (char)(code >> 24), (char)(code >> 16), (char)(code >> 8), (char)code, 0 };
    for (int i = 0; i < 4; i++) {
        if (text[i] < 32 || text[i] > 126) {
            return [NSString stringWithFormat:@"0x%08x", (unsigned)code];
        }
    }
    return @(text);
}

// Report only formats already loaded on enabled tracks. A list of available
// playlist variants cannot tell us which codec was active at failure.
static void NXLogFailureTracks(AVPlayerItem* item) {
    NSMutableArray<NSString*>* formats = [NSMutableArray array];
    for (AVPlayerItemTrack* track in item.tracks) {
        if (!track.enabled) {
            continue;
        }
        AVAssetTrack* source = track.assetTrack;
        if (!source || [source statusOfValueForKey:@"formatDescriptions" error:nil] != AVKeyValueStatusLoaded) {
            continue;
        }
        for (id description in source.formatDescriptions) {
            CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)description;
            FourCharCode type = CMFormatDescriptionGetMediaType(format);
            if (type == kCMMediaType_Video || type == kCMMediaType_Audio) {
                [formats addObject:[NSString stringWithFormat:@"%@/%@", NXFourCC(type),
                                    NXFourCC(CMFormatDescriptionGetMediaSubType(format))]];
            }
        }
    }
    AVPlayerItemAccessLogEvent* access = item.accessLog.events.lastObject;
    NXLog(@"quality: enabled track formats %@, presentation %.0fx%.0f, indicated bitrate %.0f, stalls %ld",
          formats.count ? [formats componentsJoinedByString:@", "] : @"unavailable",
          item.presentationSize.width, item.presentationSize.height,
          access ? access.indicatedBitrate : -1.0, access ? (long)access.numberOfStalls : -1L);
}

// AVFoundation can wrap a CoreMedia failure. Keep the nested codes and
// playback position without logging URLs, userInfo or request parameters.
static void NXLogPlaybackFailure(NSString* event, AVPlayerItem* item, NSError* error) {
    NSMutableArray<NSString*>* codes = [NSMutableArray array];
    while ([error isKindOfClass:NSError.class] && codes.count < 6) {
        [codes addObject:[NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code]];
        error = error.userInfo[NSUnderlyingErrorKey];
    }
    NXLog(@"quality: %@ at %.2f of %.2f s: %@%@", event, CMTimeGetSeconds(item.currentTime),
          CMTimeGetSeconds(item.duration), codes.count ? [codes componentsJoinedByString:@" -> "] : @"unknown error",
          NXFullQualityNote());
    NXLogFailureTracks(item);
}

static void NXWatchPlaybackErrors(void) {
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:AVPlayerItemNewErrorLogEntryNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification* note) {
                        AVPlayerItem* item = note.object;
                        AVPlayerItemErrorLogEvent* e = item.errorLog.events.lastObject;
                        if (!e) {
                            return;
                        }
                        NSString* line = [NSString stringWithFormat:@"error %ld %@", (long)e.errorStatusCode,
                                                                    e.errorDomain ?: @"?"];
                        if (NXOnce([NSString stringWithFormat:@"%p %@", item, line])) {
                            NXLog(@"quality: playback %@ at %.2f s%@", line, CMTimeGetSeconds(item.currentTime),
                                  NXFullQualityNote());
                        }
                    }];
    [center addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification* note) {
                        AVPlayerItem* item = note.object;
                        NSError* error = note.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey] ?: item.error;
                        NXLogPlaybackFailure(@"PLAYBACK STOPPED", item, error);
                    }];
}

void NXQualityLogInstall(void) {
    NXWatchPlaybackErrors();
    if (![NSUserDefaults.standardUserDefaults boolForKey:NXFullQualityKey]) {
        NXLog(@"quality: Full Quality off, leaving Netflix's stream filters untouched");
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        CGSize native = UIScreen.mainScreen.nativeBounds.size;
        sScreenLongSide = MAX(native.width, native.height);
        NXLog(@"quality: screen long side %.0f px, Full Quality %@", sScreenLongSide,
              [NSUserDefaults.standardUserDefaults boolForKey:NXFullQualityKey] ? @"on" : @"off");
    });
    NSMutableArray* pending = [@[ @"MediaController", @"_TtC4SVOD18SVODManifestFilter" ] mutableCopy];
    NXHookPending(pending, 0);
}

void NXQualityLogItem(AVPlayerItem* item, BOOL requestVariants) {
    static __weak AVPlayerItem* last;
    static __weak AVPlayerItem* failed;
    if (item && item.status == AVPlayerItemStatusFailed && item != failed) {
        failed = item;
        NXLogPlaybackFailure(@"PLAYER ITEM FAILED", item, item.error);
    }
    if (!requestVariants || !item || item == last) {
        return;
    }
    last = item;
    if (![item.asset isKindOfClass:AVURLAsset.class]) {
        NXLog(@"quality: player item's asset is %@; no variant list", NSStringFromClass(item.asset.class));
        return;
    }
    AVURLAsset* asset = (AVURLAsset*)item.asset;
    // Only the item's address goes into the block: holding the item there could make
    // a background queue the one that releases it.
    const void* tag = (__bridge const void*)item;
    [asset loadValuesAsynchronouslyForKeys:@[ @"variants" ] completionHandler:^{
        NSError* error = nil;
        if ([asset statusOfValueForKey:@"variants" error:&error] != AVKeyValueStatusLoaded) {
            NXLog(@"quality: variants not loaded: %@", error.localizedDescription ?: @"no reason given");
            return;
        }
        NSArray<AVAssetVariant*>* variants = asset.variants;
        NXLog(@"quality: item %p was given %lu variants", tag, (unsigned long)variants.count);
        NSUInteger shown = 0;
        for (AVAssetVariant* variant in variants) {
            if (shown++ == 40) {
                NXLog(@"quality: item %p  (rest not listed)", tag);
                break;
            }
            AVAssetVariantVideoAttributes* video = variant.videoAttributes;
            if (!video) {
                continue;
            }
            FourCharCode codec = video.codecTypes.firstObject.unsignedIntValue;
            NXLog(@"quality: item %p  variant %.0fx%.0f  peak %.0f  average %.0f bit/s  %@", tag, video.presentationSize.width,
                  video.presentationSize.height, variant.peakBitRate, variant.averageBitRate, codec ? NXFourCC(codec) : @"?");
        }
    }];
}
