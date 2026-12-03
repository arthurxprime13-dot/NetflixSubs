#import "NXTimingProbe.h"
#import "NXHook.h"
#import "NXLog.h"
#import "NXProbeParse.h"
#import <objc/runtime.h>
#import <objc/message.h>

// Class and selector names read from Netflix 26.7.0 (NFPlaylistGeneration).
static NSString* const kSidxClass = @"LinearSidxInfo";
static NSString* const kSidxFactoryClass = @"LinearSidxInfoFactory";

static const NSUInteger kMaxEntries = 65535;      // a sidx counts its references in 16 bits
static const NSUInteger kMaxSegments = 20000;     // per playlist
static const NSUInteger kMaxDumps = 60;           // full tables written per launch
static const NSUInteger kMaxRepeatLines = 60;     // "same as" lines per launch
static const NSUInteger kTokensPerLine = 100;

static char kEntriesKey;  // NSMutableData of uint32 durations, on a LinearSidxInfo
static char kMediaKey;    // NSNumber streamMediaType from the factory

static dispatch_queue_t sQueue;  // owns the three below
static NSMutableDictionary<NSString*, NSNumber*>* sDumps;  // table key : dump number
static NSUInteger sRepeats;
static BOOL sFullWarned;

// Writes one table, or a note that it was written before. Probe queue only.
static void NXWriteTable(NSString* kind, NSString* header, NSData* values, NSString* unit) {
    const uint32_t* v = values.bytes;
    NSUInteger count = values.length / sizeof(uint32_t);
    NSString* key = [NSString stringWithFormat:@"%@ %@ %lu %llx", kind, unit, (unsigned long)count,
                                               nxp_hash(values.bytes, values.length)];
    NSNumber* seen = sDumps[key];
    if (seen) {
        if (sRepeats++ < kMaxRepeatLines) {
            NXTimingLog(@"%@: %@; same table as dump %@", kind, header, seen);
        }
        return;
    }
    if (sDumps.count >= kMaxDumps) {
        if (!sFullWarned) {
            sFullWarned = YES;
            NXTimingLog(@"%lu tables written this launch; further new ones are not", (unsigned long)kMaxDumps);
        }
        return;
    }
    NSUInteger number = sDumps.count + 1;
    sDumps[key] = @(number);
    NXTimingLog(@"%@ dump %lu: %@", kind, (unsigned long)number, header);
    NSMutableString* line = [NSMutableString string];
    NSUInteger tokens = 0, first = 0;
    for (NSUInteger i = 0; i < count;) {
        NSUInteger run = nxp_run(v, count, i);
        if (run > 1) {
            [line appendFormat:@" %u*%lu", v[i], (unsigned long)run];
        } else {
            [line appendFormat:@" %u", v[i]];
        }
        i += run;
        if (++tokens == kTokensPerLine || i >= count) {
            NXTimingLog(@"dump %lu from #%lu (%@):%@", (unsigned long)number, (unsigned long)first, unit, line);
            [line setString:@""];
            tokens = 0;
            first = i;
        }
    }
    NXLog(@"timing probe: %@ dump %lu written to NXSubs-timing.txt: %@", kind, (unsigned long)number, header);
}

#pragma mark Fragment tables (sidx)

static unsigned long long NXUnsigned(id object, NSString* name, char type) {
    SEL sel = NSSelectorFromString(name);
    Method method = class_getInstanceMethod(object_getClass(object), sel);
    char actual[8] = { 0 };
    if (method) {
        method_getReturnType(method, actual, sizeof(actual));
    }
    if (actual[0] != type) {
        return 0;  // not there or changed: written as 0
    }
    switch (type) {
        case 'S':
            return ((unsigned short (*)(id, SEL))objc_msgSend)(object, sel);
        case 'I':
            return ((unsigned int (*)(id, SEL))objc_msgSend)(object, sel);
        case 'Q':
            return ((unsigned long long (*)(id, SEL))objc_msgSend)(object, sel);
        default:
            return 0;
    }
}

static void NXNoteSubsegment(id info, uint32_t duration) {
    @synchronized(info) {
        NSMutableData* entries = objc_getAssociatedObject(info, &kEntriesKey);
        if (!entries) {
            entries = [NSMutableData data];
            objc_setAssociatedObject(info, &kEntriesKey, entries, OBJC_ASSOCIATION_RETAIN);
        }
        if (entries.length < kMaxEntries * sizeof(uint32_t)) {
            [entries appendBytes:&duration length:sizeof(duration)];
        }
    }
}

static void NXDumpSidx(id info) {
    NSData* entries;
    @synchronized(info) {
        entries = [objc_getAssociatedObject(info, &kEntriesKey) copy];
    }
    if (!entries.length) {
        return;
    }
    NSNumber* media = objc_getAssociatedObject(info, &kMediaKey);
    unsigned long long timescale = NXUnsigned(info, @"timescale", 'I');
    unsigned long long references = NXUnsigned(info, @"referenceCount", 'S');
    unsigned long long moof = NXUnsigned(info, @"firstMoofOffset", 'Q');
    dispatch_async(sQueue, ^{
        const uint32_t* v = entries.bytes;
        NSUInteger count = entries.length / sizeof(uint32_t);
        unsigned long long ticks = 0;
        for (NSUInteger i = 0; i < count; i++) {
            ticks += v[i];
        }
        NSString* total = timescale ? [NSString stringWithFormat:@"%.3f s", (double)ticks / timescale] : @"? s";
        NSString* header = [NSString stringWithFormat:@"media type %@, timescale %llu, %lu subsegments of %llu, total %@, "
                                                      @"first moof offset %llu",
                                                      media ?: @"?", timescale, (unsigned long)count, references, total, moof];
        NXWriteTable(@"sidx", header, entries, @"ticks, value*count");
    });
}

static BOOL NXHookSidx(void) {
    Class info = NSClassFromString(kSidxClass);
    Class factory = NSClassFromString(kSidxFactoryClass);
    if (!info || !factory) {
        return NO;
    }
    SEL makeSel = NSSelectorFromString(@"sidxInfoWithFirstMoofOffset:timescale:reference_count:streamMediaType:isMcClearenStream:");
    BOOL tagged = NXSwapMethod(factory, makeSel, "@@:QISqB", ^IMP(IMP original) {
        return imp_implementationWithBlock(^id(id self_, unsigned long long moof, unsigned int timescale,
                                               unsigned short references, long long media, bool clear) {
            id made = ((id (*)(id, SEL, unsigned long long, unsigned int, unsigned short, long long, bool))original)(
                self_, makeSel, moof, timescale, references, media, clear);
            if (made) {
                objc_setAssociatedObject(made, &kMediaKey, @(media), OBJC_ASSOCIATION_RETAIN);
            }
            return made;
        });
    });
    SEL addSel = NSSelectorFromString(@"addSidxEntryWithReferencedSize:subsegmentDuration:ssixEntryMoofAndIFrameSize:");
    BOOL added = NXSwapMethod(info, addSel, "v@:III", ^IMP(IMP original) {
        return imp_implementationWithBlock(^void(id self_, unsigned int size, unsigned int duration, unsigned int iframe) {
            // Noted first: the original announces the full table from inside the last call.
            NXNoteSubsegment(self_, duration);
            ((void (*)(id, SEL, unsigned int, unsigned int, unsigned int))original)(self_, addSel, size, duration, iframe);
        });
    });
    SEL doneSel = NSSelectorFromString(@"onAllSidxEntriesAdded");
    BOOL done = NXSwapMethod(info, doneSel, "v@:", ^IMP(IMP original) {
        return imp_implementationWithBlock(^void(id self_) {
            ((void (*)(id, SEL))original)(self_, doneSel);
            NXDumpSidx(self_);
        });
    });
    NXLog(@"timing probe: watching fragment tables (factory %@, entries %@, complete %@)", tagged ? @"yes" : @"no",
          added ? @"yes" : @"no", done ? @"yes" : @"no");
    return YES;
}

static void NXHookSidxSoon(int attempt) {
    if (NXHookSidx()) {
        return;
    }
    if (attempt >= 30) {
        NXLog(@"timing probe: never found %@", kSidxClass);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        NXHookSidxSoon(attempt + 1);
    });
}

#pragma mark Playlists given to AVPlayer

static void NXDumpPlaylist(NSData* data) {
    NSMutableData* values = [NSMutableData dataWithLength:kMaxSegments * sizeof(uint32_t)];
    NXPPlaylist p;
    if (!nxp_parse_playlist(data.bytes, data.length, values.mutableBytes, kMaxSegments, &p)) {
        return;
    }
    values.length = p.stored * sizeof(uint32_t);
    if (!p.segments) {
        NXTimingLog(@"playlist: %lu variants, %lu I-frame variants, no segments (%lu bytes)", (unsigned long)p.variants,
                    (unsigned long)p.iframeVariants, (unsigned long)data.length);
        return;
    }
    NSString* header = [NSString stringWithFormat:@"%lu segments (%lu listed, %lu unreadable), total %.3f s, I-frames only %@, "
                                                  @"%lu byte ranges, %lu discontinuities",
                                                  (unsigned long)p.segments, (unsigned long)p.stored,
                                                  (unsigned long)p.unreadable, p.totalMs / 1000.0,
                                                  p.iframesOnly ? @"yes" : @"no", (unsigned long)p.byteRanges,
                                                  (unsigned long)p.discontinuities];
    NXWriteTable(p.iframesOnly ? @"I-frame playlist" : @"playlist", header, values, @"ms, value*count");
}

static void NXHookPlaylists(void) {
    SEL sel = @selector(respondWithData:);
    static BOOL reached;
    BOOL hooked = NXSwapMethod(AVAssetResourceLoadingDataRequest.class, sel, "v@:@", ^IMP(IMP original) {
        return imp_implementationWithBlock(^void(id self_, NSData* data) {
            if (data.length >= 7 && memcmp(data.bytes, "#EXTM3U", 7) == 0) {
                NSData* kept = [data copy];
                dispatch_async(sQueue, ^{
                    if (!reached) {
                        reached = YES;
                        NXLog(@"timing probe: first playlist seen (the hook is reached)");
                    }
                    NXDumpPlaylist(kept);
                });
            }
            ((void (*)(id, SEL, NSData*))original)(self_, sel, data);
        });
    });
    NXLog(@"timing probe: watching playlists %@", hooked ? @"yes" : @"no");
}

#pragma mark -

void NXTimingProbeInstall(void) {
    sQueue = dispatch_queue_create("nxsubs.timing", DISPATCH_QUEUE_SERIAL);
    sDumps = [NSMutableDictionary dictionary];
    NXTimingLog(@"---- launch");
    NXHookPlaylists();
    NXHookSidxSoon(0);
}

void NXTimingProbeItem(AVPlayerItem* item, NSString* show, NSString* episode) {
    static __weak AVPlayerItem* last;
    if (!item || item == last) {
        return;
    }
    double duration = CMTimeGetSeconds(item.duration);
    if (!isfinite(duration) || duration <= 0) {
        return;  // not known yet; asked again later
    }
    last = item;
    NSString* scheme = [item.asset isKindOfClass:AVURLAsset.class] ? ((AVURLAsset*)item.asset).URL.scheme : nil;
    NXTimingLog(@"playing item %p: duration %.4f s, scheme %@, show %@ %@", item, duration, scheme ?: @"?", show ?: @"?",
                episode ?: @"?");
}
