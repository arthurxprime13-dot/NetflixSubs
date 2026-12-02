//  Your own subtitles (fansub .ass, or .srt / .vtt), drawn by libass exactly as
//  mpv draws them: styles, positions, signs, karaoke, embedded or added fonts.

#import <UIKit/UIKit.h>

@interface NXSubtitles : NSObject

// Folder of extra fonts (.ttf/.otf/.ttc) libass may use besides the system's.
+ (NSURL*)fontsFolder;

// Loads a subtitle file (.ass/.ssa, .srt, .vtt). NO with a reason on failure.
- (BOOL)loadURL:(NSURL*)url error:(NSString**)error;

@property (nonatomic, readonly) NSString* name;  // file name, nil if none loaded
@property (nonatomic, readonly) BOOL loaded;

// Size of the video picture in pixels (for the script's aspect ratio).
@property (nonatomic) CGSize videoSize;

// Draws the subtitles for `seconds` into an image the size of `pixels`
// (the on-screen video rectangle in pixels). *changed is NO when the picture is
// the same as last time (so the caller can keep the old image).
- (CGImageRef)copyImageAt:(double)seconds pixels:(CGSize)pixels changed:(BOOL*)changed CF_RETURNS_RETAINED;

- (void)unload;

// For timing matching and stats.
@property (nonatomic, readonly) int lineCount;
@property (nonatomic, readonly) CGSize playRes;
@property (nonatomic, readonly) double lastLineEnd;   // seconds
@property (nonatomic, readonly) double renderMs;      // libass time for the last new frame
// Start/end (seconds, as CGPoint x/y) of spoken lines: sign, song, karaoke and
// positioned events are left out; sorted by start, one per start time.
- (NSArray<NSValue*>*)dialogueTimes;

// The event (sign or line) starting nearest to `seconds`, within `window` seconds;
// signs (positioned / moving events or sign styles) are preferred over dialogue.
// Keys: start (NSNumber, seconds), label (short text), sign (BOOL NSNumber). nil if none.
- (NSDictionary*)eventStartingNear:(double)seconds within:(double)window;

@end
