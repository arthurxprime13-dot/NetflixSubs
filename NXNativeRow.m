#import "NXNativeRow.h"
#import "NXNativeOffsets.h"
#import "NXLog.h"

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>

// Swift runtime entry points, looked up by name.
static void* (*NXSwiftAlloc)(const void* metadata, size_t size, size_t alignMask);
static void* (*NXSwiftRetain)(void*);
static void (*NXSwiftRelease)(void*);
typedef struct { uint64_t countAndFlags; void* object; } NXString;
static NXString (*NXStringFromNS)(NSString*);  // returns a +1 Swift String in x0, x1
static const void* (*NXTypeByMangledName)(const char* name, size_t length, const void* environment,
                                          const void* const* arguments);
typedef struct { const void* metadata; size_t state; } NXMetadataResponse;
static NXMetadataResponse (*NXArrayStorageAccessor)(size_t request, const void* element);  // _ContiguousArrayStorage<T>

typedef struct { void* audio; void* subtitle; } NXPair;

// Native Swift array storage: isa, refcount, count, capacity << 1 | flag, elements.
enum { kArrayCount = 0x10, kArrayCapacity = 0x18, kArrayElements = 0x20, kMaxOptions = 500 };

// The last few arrays seen and the copies made from them. Both are kept alive, so a
// source address cannot be reused while cached, and a row's closure may still read
// an element of a slightly older render.
typedef struct { void* source; void* result; BOOL on; } NXCached;
static NXCached NXCache[4];
static NSString* NXCachedTitles[4];
static unsigned NXCacheNext;
static NXString NXRowID;  // 13 bytes: stored inline, so equal ids have equal words
static NXString NXEmpty;
static id<NXNativeRowHost> (*NXHost)(void);
static BOOL NXShown;  // the row has been put in a list at least once

// The class of Netflix's subtitle arrays (_ContiguousArrayStorage<PrismModels.SubtitleOption>),
// needed to build a list when Netflix's own is empty. Taken from a real array when one has
// been seen; otherwise looked up by name. Either way it is checked against the other.
static const void* NXSeenArrayClass;
static const void* NXNamedArrayClass;
static BOOL NXNamedLookedUp;

static const void* NXLookUpArrayClass(void) {
    if (!NXNamedLookedUp) {
        NXNamedLookedUp = YES;
        static const char name[] = "s23_ContiguousArrayStorageCy11PrismModels14SubtitleOptionVG";
        static const char element[] = "11PrismModels14SubtitleOptionV";  // a top-level struct in Argo's __swift5_types
        NXNamedArrayClass = NXTypeByMangledName ? NXTypeByMangledName(name, sizeof(name) - 1, NULL, NULL) : NULL;
        const void* elementType = NXTypeByMangledName ? NXTypeByMangledName(element, sizeof(element) - 1, NULL, NULL) : NULL;
        const void* viaAccessor = elementType && NXArrayStorageAccessor ? NXArrayStorageAccessor(0, elementType).metadata : NULL;
        NXLog(@"native row: lookups: array %p, element %p, array via accessor %p (accessor %s)", NXNamedArrayClass,
              elementType, viaAccessor, NXArrayStorageAccessor ? "found" : "missing");
        if (!NXNamedArrayClass) {
            NXNamedArrayClass = viaAccessor;
        }
        NXLog(@"native row: array class by name %p%@", NXNamedArrayClass,
              NXSeenArrayClass ? (NXSeenArrayClass == NXNamedArrayClass ? @" (same as Netflix's)" : @" (DIFFERS from Netflix's)") : @"");
    }
    return NXNamedArrayClass;
}

static void NXNoteArrayClass(const void* cls) {
    if (NXSeenArrayClass == cls) {
        return;
    }
    NXSeenArrayClass = cls;
    if (NXNamedLookedUp && NXNamedArrayClass && cls != NXNamedArrayClass) {
        NXLog(@"native row: Netflix's array class %p differs from the one found by name %p; using Netflix's", cls,
              NXNamedArrayClass);
    }
}

static const void* NXArrayClass(void) {
    return NXSeenArrayClass ?: NXLookUpArrayClass();
}

static uint8_t* NXElement(void* array, uint64_t index) {
    return (uint8_t*)array + kArrayElements + index * NX_OPT_STRIDE;
}

static uint64_t NXCount(void* array) {
    return *(uint64_t*)((uint8_t*)array + kArrayCount);
}

static NXString NXStringAt(const uint8_t* element, size_t offset) {
    return *(const NXString*)(element + offset);
}

static BOOL NXSameString(NXString a, NXString b) {
    return a.countAndFlags == b.countAndFlags && a.object == b.object;
}

static BOOL NXPlausiblePointer(void* array) {
    uintptr_t p = (uintptr_t)array;
    return p && !(p & 7) && !(p >> 48);
}

// Netflix's list has no subtitles at all (Swift's shared empty array, or another empty one).
static BOOL NXEmptyOptions(void* array) {
    return NXPlausiblePointer(array) && NXCount(array) == 0;
}

static BOOL NXPlausibleOptions(void* array) {
    if (!NXPlausiblePointer(array)) {
        return NO;
    }
    uint64_t count = NXCount(array);
    if (count == 0 || count > kMaxOptions) {
        return NO;
    }
    if ((*(uint64_t*)((uint8_t*)array + kArrayCapacity) >> 1) < count) {
        return NO;
    }
    for (uint64_t i = 0; i < count; i++) {
        for (int f = 0; f < 5; f++) {
            if (NXElement(array, i)[NX_OPT_FLAGS + f] > 1) {
                return NO;
            }
        }
    }
    return YES;
}

static void NXRetainElement(const uint8_t* element) {
    NXSwiftRetain(NXStringAt(element, NX_OPT_BCP47).object);
    NXSwiftRetain(NXStringAt(element, NX_OPT_ID).object);
    NXSwiftRetain(NXStringAt(element, NX_OPT_LABEL).object);
}

// Netflix's array plus the fansub row. Returns a reference owned by the cache, or
// `source` itself when anything looks wrong.
static void* NXWithFansubRow(void* source) {
    BOOL empty = NSThread.isMainThread && NXEmptyOptions(source);
    const void* cls = NULL;
    if (empty) {
        cls = NXArrayClass();
    } else if (NSThread.isMainThread && NXPlausibleOptions(source)) {
        cls = *(void**)source;
        NXNoteArrayClass(cls);
    }
    if (!cls) {
        static BOOL logged;
        if (!logged) {
            logged = YES;
            NXLog(@"native row: subtitle array not usable (main thread %d, empty %d)", NSThread.isMainThread, empty);
        }
        return source;
    }
    id<NXNativeRowHost> host = NXHost();
    BOOL on = [host trackOn];
    NSString* title = [host fansubTrackTitle];
    for (unsigned i = 0; i < 4; i++) {
        if (NXCache[i].source == source && NXCache[i].on == on && [NXCachedTitles[i] isEqualToString:title]) {
            NXShown = YES;
            return NXCache[i].result;
        }
    }

    uint64_t count = NXCount(source);
    size_t size = kArrayElements + (count + 1) * NX_OPT_STRIDE;
    uint8_t* result = NXSwiftAlloc(cls, size, 7);
    *(uint64_t*)(result + kArrayCount) = count + 1;
    // The low bit ("elements bridge verbatim") is 0 for a struct element such as SubtitleOption.
    uint64_t flag = empty ? 0 : (*(uint64_t*)((uint8_t*)source + kArrayCapacity) & 1);
    *(uint64_t*)(result + kArrayCapacity) = ((count + 1) << 1) | flag;
    if (count) {
        memcpy(result + kArrayElements, NXElement(source, 0), count * NX_OPT_STRIDE);
    }
    for (uint64_t i = 0; i < count; i++) {
        NXRetainElement(NXElement(result, i));
        if (on) {
            NXElement(result, i)[NX_OPT_IS_SELECTED] = 0;
        }
    }
    uint8_t* row = NXElement(result, count);
    memset(row, 0, NX_OPT_STRIDE);
    NXString label = NXStringFromNS(title);
    NXSwiftRetain(NXRowID.object);
    NXSwiftRetain(NXEmpty.object);
    *(NXString*)(row + NX_OPT_BCP47) = NXEmpty;
    *(NXString*)(row + NX_OPT_ID) = NXRowID;
    *(NXString*)(row + NX_OPT_LABEL) = label;
    row[NX_OPT_IS_SELECTED] = on ? 1 : 0;

    unsigned slot = NXCacheNext++ % 4;
    if (NXCache[slot].source) {
        NXSwiftRelease(NXCache[slot].source);
        NXSwiftRelease(NXCache[slot].result);
    }
    NXSwiftRetain(source);
    NXCache[slot] = (NXCached){ source, result, on };
    NXCachedTitles[slot] = [title copy];
    NXShown = YES;
    static BOOL logged[2];  // [0] a list with options, [1] an empty list
    if (!logged[empty]) {
        logged[empty] = YES;
        NXLog(@"native row: added to Netflix's %llu subtitle options", count);
    }
    return result;
}

// Slot 0. Borrowed in, borrowed out: Netflix retains what it gets back.
static void* NXStoreOptions(void* subtitle) {
    return NXWithFansubRow(subtitle);
}

// Slot 1. The getter returned an owned (+1) array; hand back an owned one.
static NXPair NXPlaygraphOptions(void* audio, void* subtitle) {
    void* result = NXWithFansubRow(subtitle);
    if (result != subtitle) {
        NXSwiftRetain(result);
        NXSwiftRelease(subtitle);
    }
    return (NXPair){ audio, result };
}

// Slot 2. A subtitle row was tapped. Returns the option Netflix should act on, or
// NULL to swallow the tap.
static const uint8_t* NXPicked(const uint8_t* option) {
    if (!option || !NSThread.isMainThread) {
        return option;
    }
    NXString picked = NXStringAt(option, NX_OPT_ID);
    id<NXNativeRowHost> host = NXHost();
    if (NXSameString(picked, NXRowID)) {
        if (![host hasFansub]) {
            NXLog(@"native row tapped with no file; opening the importer");
            dispatch_async(dispatch_get_main_queue(), ^{
                [host panelImport];
            });
            return NULL;
        }
        // Netflix's own "Off", from the untouched array of the newest render.
        const NXCached* newest = &NXCache[(NXCacheNext + 3) % 4];
        const uint8_t* off = NULL;
        for (uint64_t i = 0; newest->source && i < NXCount(newest->source); i++) {
            if (NXElement(newest->source, i)[NX_OPT_IS_NONE]) {
                off = NXElement(newest->source, i);
                break;
            }
        }
        [host setTrackOn:YES];
        NXLog(@"native row tapped: fansub on, Netflix %@", off ? @"set to Off" : @"has no Off option");
        return off;
    }
    // One of Netflix's own subtitle rows: the fansub track goes off.
    for (unsigned c = 0; c < 4; c++) {
        void* source = NXCache[c].source;
        for (uint64_t i = 0; source && i < NXCount(source); i++) {
            if (NXSameString(picked, NXStringAt(NXElement(source, i), NX_OPT_ID))) {
                if ([host trackOn]) {
                    NXLog(@"native list: Netflix subtitle picked; fansub off");
                    [host setTrackOn:NO];
                }
                return option;
            }
        }
    }
    return option;
}

static const struct mach_header_64* NXMainExecutable(intptr_t* slide) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header_64* header = (const struct mach_header_64*)_dyld_get_image_header(i);
        if (header && header->magic == MH_MAGIC_64 && header->filetype == MH_EXECUTE) {
            *slide = _dyld_get_image_vmaddr_slide(i);
            return header;
        }
    }
    return NULL;
}

static BOOL NXUUIDMatches(const struct mach_header_64* header) {
    static const uint8_t expected[16] = NX_ARGO_UUID;
    const uint8_t* command = (const uint8_t*)(header + 1);
    const uint8_t* end = command + header->sizeofcmds;
    for (uint32_t i = 0; i < header->ncmds && command + sizeof(struct load_command) <= end; i++) {
        const struct load_command* load = (const struct load_command*)command;
        if (load->cmd == LC_UUID) {
            return memcmp(((const struct uuid_command*)load)->uuid, expected, 16) == 0;
        }
        if (!load->cmdsize) {
            break;
        }
        command += load->cmdsize;
    }
    return NO;
}

BOOL NXNativeRowShown(void) {
    return NXShown;
}

BOOL NXNativeRowInstall(id<NXNativeRowHost> (*host)(void)) {
    intptr_t slide = 0;
    const struct mach_header_64* header = NXMainExecutable(&slide);
    if (!header || !NXUUIDMatches(header)) {
        NXLog(@"native row off: this is not the Netflix build in NXNativeOffsets.h");
        return NO;
    }
    const uint8_t* base = (const uint8_t*)header;
    static const uint32_t cave[] = NX_CAVE_WORDS;
    static const struct { uint32_t rva, word; } sites[] = {
        { NX_RVA_STORE, NX_NEW_STORE },
        { NX_RVA_PLAYGRAPH, NX_NEW_PLAYGRAPH },
        { NX_RVA_PICK_STORE, NX_NEW_PICK_STORE },
        { NX_RVA_PICK_PLAYGRAPH, NX_NEW_PICK_PLAYGRAPH },
    };
    if (memcmp(base + NX_RVA_CAVE, cave, sizeof(cave)) != 0) {
        NXLog(@"native row off: the executable is not patched (use tools/patch_ipa.py)");
        return NO;
    }
    for (size_t i = 0; i < sizeof(sites) / sizeof(sites[0]); i++) {
        if (*(const uint32_t*)(base + sites[i].rva) != sites[i].word) {
            NXLog(@"native row off: patch site 0x%x does not match", sites[i].rva);
            return NO;
        }
    }
    NXSwiftAlloc = dlsym(RTLD_DEFAULT, "swift_allocObject");
    NXSwiftRetain = dlsym(RTLD_DEFAULT, "swift_bridgeObjectRetain");
    NXSwiftRelease = dlsym(RTLD_DEFAULT, "swift_bridgeObjectRelease");
    NXStringFromNS = dlsym(RTLD_DEFAULT, "$sSS10FoundationE36_unconditionallyBridgeFromObjectiveCySSSo8NSStringCSgFZ");
    NXTypeByMangledName = dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInProcess");  // optional: empty lists only
    NXArrayStorageAccessor = dlsym(RTLD_DEFAULT, "$ss23_ContiguousArrayStorageCMa");    // optional: empty lists only
    if (!NXSwiftAlloc || !NXSwiftRetain || !NXSwiftRelease || !NXStringFromNS) {
        NXLog(@"native row off: Swift runtime functions not found");
        return NO;
    }
    NXHost = host;
    NXRowID = NXStringFromNS(@"nxsubs.fansub");
    NXEmpty = NXStringFromNS(@"");
    void** slots = (void**)(base + NX_RVA_SLOTS);
    slots[0] = (void*)NXStoreOptions;
    slots[1] = (void*)NXPlaygraphOptions;
    slots[2] = (void*)NXPicked;
    NXLog(@"native row installed (slide 0x%lx)", (unsigned long)slide);
    return YES;
}
