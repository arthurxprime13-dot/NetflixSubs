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

// The subtitles for `seconds` as an image the size of `pixels`. `picture` is the video
// picture within it, in pixels: the whole of it, or reaching beyond it when the screen
// cuts the picture off (signs keep their place in the picture, dialogue stays in the
// image). Rendering runs on a background queue: when that frame is ready
// *ready is YES and the result is its picture (NULL = nothing on screen); otherwise it
// is requested (replacing an older request) and onFrameReady runs on the main thread
// once it is done. Main thread.
- (CGImageRef)copyImageAt:(double)seconds pixels:(CGSize)pixels picture:(CGRect)picture ready:(BOOL*)ready
    CF_RETURNS_RETAINED;

// Renders a frame ahead of time (the next video frame while playing). Main thread.
- (void)prepareImageAt:(double)seconds pixels:(CGSize)pixels picture:(CGRect)picture;

// Called on the main thread when a frame asked for by copyImageAt: is ready.
@property (nonatomic, copy) void (^onFrameReady)(void);

- (void)unload;

// For timing matching and stats.
@property (nonatomic, readonly) int lineCount;
@property (nonatomic, readonly) CGSize playRes;
@property (nonatomic, readonly) double lastLineEnd;   // seconds
@property (nonatomic, readonly) double renderMs;      // libass + blending time for the last new frame
// The slowest render since the last call, as text (nil if none), and resets it.
- (NSString*)takeSlowestRender;
// Start/end (seconds, as CGPoint x/y) of spoken lines: sign, song, karaoke and
// positioned events are left out; sorted by start, one per start time.
- (NSArray<NSValue*>*)dialogueTimes;

// The event (sign or line) starting nearest to `seconds`, within `window` seconds;
// signs (positioned / moving events or sign styles) are preferred over dialogue.
// Keys: start (NSNumber, seconds), label (short text), sign (BOOL NSNumber). nil if none.
- (NSDictionary*)eventStartingNear:(double)seconds within:(double)window;

@end
