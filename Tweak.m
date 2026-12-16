//  NXSubs: your own subtitles and Outplayer-style gestures in Netflix.
//
//  Netflix plays video through AVFoundation (AVPlayer + AVPlayerLayer). Twice a
//  second this tweak looks through the app's windows for a visible AVPlayerLayer,
//  and while one is on screen it
//    - draws the loaded subtitle file over the picture with libass, timed from
//      the AVPlayer's current time (plus an adjustable delay), and hides Netflix's
//      own subtitle layer meanwhile; picking a Netflix language switches it off;
//    - adds a real fansub row to Netflix's Subtitles options, plus a settings panel;
//    - with a subtitle folder chosen, loads the file for the episode Netflix shows
//      ("S1:E2" -> a file named ...S01E02...);
//    - adds gesture recognizers to the window, next to Netflix's own:
//        swipe left / right            seek (Outplayer-style HUD)
//        swipe up / down, right 30 %   volume (Outplayer's zones)
//        swipe up / down, left 30 %    brightness
//        tap and hold                  2x speed while held
//        two-finger tap                play / pause (fingers well on the picture)
//        pinch                         zoom, with Outplayer's levels
//        two-finger swipe              move a picture zoomed past the screen
//    - with haptics for all of the above. The side buttons keep iOS's volume pill.
//  Taps, Netflix's buttons and its timeline are left to Netflix; once one of these
//  gestures starts, Netflix's own taps wait for it, so its controls stay hidden.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>
#import <stdlib.h>
#import <mach/mach.h>
#import <os/proc.h>
#import "NXGestureZones.h"
#import "NXHook.h"
#import "NXPiP.h"
#import "NXZoom.h"
#import "NXSubtitles.h"
#import "NXHUD.h"
#import "NXLog.h"
#import "NXNativeRow.h"
#import "NXQualityLog.h"
#import "NXMenu.h"
#import "NXSync.h"
#import "NXFrameRate.h"
#import "NXTimingProbe.h"

static const NSTimeInterval kScanInterval = 0.5;
// The two-finger tap ignores a touch this near an edge (a share of the screen's side).
static const CGFloat kTapEdge = 0.1;
static const double kSeekSpanMax = 180;  // seconds for a swipe across the whole screen
static const NSTimeInterval kPreviewInterval = 0.15;
static const CGFloat kMaxRenderScale = 2;
static const NSTimeInterval kMemoryInterval = 60;  // how often memory is logged while a player shows
static const NSTimeInterval kVolumeViewTouch = 4;    // the volume view's stay after a touch in the volume zone
static const NSTimeInterval kVolumeViewAfter = 1.5;  // and after a volume swipe

static NSString* const kDelaysKey = @"NXSubsDelays";          // { subtitle file name : seconds }
static NSString* const kLastDelayKey = @"NXSubsLastDelay";    // starting delay for new files
static NSString* const kCurrentKey = @"NXSubsCurrentName";    // (old) an imported file not tied to a show
static NSString* const kFolderKey = @"NXSubsFolderBookmark";  // (old) a folder not tied to a show
static NSString* const kShowFoldersKey = @"NXSubsShowFolders";  // { show : folder bookmark }
static NSString* const kShowFilesKey = @"NXSubsShowFiles";      // { show : imported file name }
static NSString* const kOffKey = @"NXSubsTrackOff";  // the fansub track is switched off (file kept)
static NSString* const kRatesKey = @"NXSubsRates";  // { subtitle file name : speed from a timing match }
static NSString* const kStatsKey = @"NXSubsStats";  // the stats panel is shown
static NSString* const kStreamDiagnosticsKey = @"NXSubsStreamDiagnostics";
// The probes cannot be removed from a running process. Keep the launch
// setting consistent for installation, item inspection and sharing.
static BOOL sStreamDiagnostics;
static const NSTimeInterval kMatchLimit = 240;      // a timing match gives up after this long
static NSString* const kHintKey = @"NXSubsHintShown4";


typedef NS_ENUM(NSInteger, NXPan) {
    NXPanNone,
    NXPanSeek,
    NXPanVolume,
    NXPanBrightness,
};

typedef NS_ENUM(NSInteger, NXPick) {
    NXPickSubtitles,
    NXPickFolder,
};

#pragma mark - Haptics

@interface NXHaptics : NSObject
+ (void)tick;     // a light detent (each 10 s of seek, each 5 % of volume...)
+ (void)bump;     // a firmer knock (an end reached, play / pause)
+ (void)thud;     // a strong knock (2x speed on)
+ (void)success;
+ (void)failure;
@end

@implementation NXHaptics
+ (UISelectionFeedbackGenerator*)selection {
    static UISelectionFeedbackGenerator* g;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g = [UISelectionFeedbackGenerator new];
    });
    return g;
}
+ (UIImpactFeedbackGenerator*)impact:(UIImpactFeedbackStyle)style {
    static NSMutableDictionary* generators;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        generators = [NSMutableDictionary dictionary];
    });
    UIImpactFeedbackGenerator* g = generators[@(style)];
    if (!g) {
        g = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
        generators[@(style)] = g;
    }
    return g;
}
+ (void)tick {
    [[self selection] selectionChanged];
    [[self selection] prepare];
}
+ (void)bump {
    [[self impact:UIImpactFeedbackStyleLight] impactOccurred];
}
+ (void)thud {
    [[self impact:UIImpactFeedbackStyleMedium] impactOccurred];
}
+ (void)success {
    [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeSuccess];
}
+ (void)failure {
    [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeError];
}
@end

#pragma mark - Memory

// What the app uses and what iOS still allows it, for the log: an app that runs out
// is killed without a word.
static NSString* NXMemory(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    double used = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS
                      ? info.phys_footprint / 1048576.0
                      : -1;
    return [NSString stringWithFormat:@"memory %.0f MB used, %.0f MB left", used, os_proc_available_memory() / 1048576.0];
}

#pragma mark - Screen text

// A piece of text on screen: a UILabel / UIButton (UIKit), or an accessibility
// element (SwiftUI and other drawn text, as VoiceOver sees it).
@interface NXItem : NSObject
@property (nonatomic, copy) NSString* text;
@property (nonatomic) CGRect frame;  // in window coordinates
@property (nonatomic, weak) UIView* view;  // the label, or the view holding the element
@property (nonatomic, strong) id element;  // the accessibility element, or nil
@end
@implementation NXItem
@end

#pragma mark - Controller

// Background of the menu's window: a touch that lands on it (outside the menu)
// closes the menu. No gesture recognizer, so nothing competes with the menu's rows.
@interface NXMenuBackground : UIView
@property (nonatomic, copy) void (^tapped)(void);
@end

@implementation NXMenuBackground
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if (touches.anyObject.view == self && self.tapped) {
        self.tapped();
    }
}
- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
}
@end

// Root of the menu's window: landscape like the player, no status bar.
@interface NXMenuOverlay : UIViewController
@end

@implementation NXMenuOverlay
- (void)loadView {
    self.view = [NXMenuBackground new];
}
- (BOOL)prefersStatusBarHidden {
    return YES;
}
- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscape;
}
@end

@interface NXController : NSObject <UIGestureRecognizerDelegate, UIDocumentPickerDelegate, NXPanelActions,
                                    AVPlayerItemLegibleOutputPushDelegate, NXNativeRowHost>
@end

@implementation NXController {
    NSTimer* _scanTimer;
    CADisplayLink* _displayLink;
    NSUInteger _frame;

    __weak AVPlayerLayer* _playerLayer;
    __weak UIView* _host;  // the view whose layer holds the player layer
    // A bare layer, not a view: Netflix's player view replaces all of its layer's
    // sublayers when it shows, hides or removes a player (episode changes). A view of
    // ours in there lost its layer behind UIKit's back, and the app crashed on it.
    CALayer* _subtitleLayer;
    int _layerReturns;  // times Netflix took it out, for the log
    NXHUD* _hud;
    NSArray<UIGestureRecognizer*>* _gestures;
    NSArray<UIGestureRecognizer*>* _exclusive;  // Netflix's gestures wait for these to fail
    UIPanGestureRecognizer* _swipe;       // one finger: seek, brightness, volume
    UITapGestureRecognizer* _twoTap;      // two fingers: play / pause
    int _tapLogs;
    UIPinchGestureRecognizer* _pinch;     // zoom
    UIPanGestureRecognizer* _drag;        // two fingers: moves a zoomed picture
    NXZoom* _zoom;
    NSTimer* _pipWatch;                   // looks for picture in picture, in the background too
    NSTimer* _pipTimer;                   // draws into the floating window while it runs
    __weak AVPictureInPictureController* _pipController;
    __weak UIWindow* _pipWindow;          // iOS's window for the floating picture
    __weak AVPlayerItem* _pipItem;        // the item the fansub is for
    CALayer* _pipLayer;
    unsigned long _pipFrames;
    CFTimeInterval _pipLookAgainAt;       // when to log the windows once more, 0 once done
    int _zoomReach;                       // the zoom level last within the pinch's reach
    MPVolumeView* _volumeView;

    // Netflix's own screens / subtitles, found by looking, never hooked.
    // Our button in Netflix's top bar (after cast / picture in picture / lock) and
    // the Fansub menu it opens.
    UIButton* _menuButton;
    NXMenu* _menu;
    UIWindow* _menuWindow;                // the menu's own window, above Netflix's: Netflix's
                                          // gestures never see its touches; a tap outside closes it
    CGRect _menuSource;                   // where the menu grows from and shrinks to (window)
    NSUInteger _menuTurn;                 // counts openings and closings
    BOOL _menuClosing;
    __weak UIView* _topAnchor;            // a Netflix top-bar button found by its label
    __weak UIView* _menuButtonMirror;     // the Netflix view whose fade our button copies
    __weak UIView* _menuButtonMirrorStop; // ...counting its opacity up to this view
    NSHashTable<UIView*>* _shifted;       // Netflix's buttons moved left to make room
    NSString* _topBarLog;
    // Netflix's subtitles in the player itself (AVFoundation's legible group), per item.
    __weak AVPlayerItem* _legibleItem;
    AVMediaSelectionOption* _legibleBefore;  // Netflix's choice before the fansub took over
    BOOL _legibleCleared;

    double _rate;  // fansub time = player time * _rate - _delay (1 unless a match found drift)
    double _gridPhase;        // where Netflix's frames sit on the frame grid (s); NAN until known
    NSString* _gridSource;    // how _gridPhase was learned
    BOOL _loggedDisplayLead;
    // Subtitle drawing, measured: frames that had to wait for the renderer.
    CFTimeInterval _waitSince;    // when the frame now wanted was first missing; 0 if none
    NSUInteger _waits;
    double _longestWait;          // ms
    CFTimeInterval _drawReportAt;
    __weak AVPlayerItem* _frameItem;  // the item _frameCached belongs to
    double _frameCached;
    NXRateMeter _rateMeter;   // measures _frameItem's frame rate

    // A running timing match: Netflix's own subtitles, heard but not drawn.
    AVPlayerItemLegibleOutput* _matchOutput;
    __weak AVPlayerItem* _matchItem;
    AVMediaSelectionOption* _matchBefore;  // Netflix's selection before the match
    NSMutableArray<NSValue*>* _matchCues;
    double _matchCueStart;                 // NAN: no cue showing
    NSString* _matchLanguage;
    NSTimer* _matchTimer;
    NXSyncResult* _lastMatch;

    UIVisualEffectView* _stats;  // the stats panel
    UILabel* _statsLabel;
    __weak UIView* _hiddenControls;       // Netflix's controls layer, hidden while the menu is open
    NSUInteger _volumeBorrows;            // see borrowVolumeViewFor:
    NSHashTable<UIView*>* _netflixVolumeViews;  // Netflix's, hidden while the player shows
    __weak UIView* _panelRoot;            // Netflix's Audio & Subtitles view holding it
    CGRect _subtitlesHeading;             // Netflix's "Subtitles" heading, in _panelRoot
    NSString* _lastScreenLog;             // what was last logged about Netflix's screens
    int _panelMisses;                     // scans in a row without the Audio & Subtitles screen
    CGRect _closeButton;                  // Netflix's "Close audio and subtitles" button, in _panelRoot
    UITapGestureRecognizer* _netflixPick;  // watches taps on Netflix's subtitle list
    NSHashTable<CALayer*>* _netflixSubtitleLayers;
    CFTimeInterval _attachedAt;
    NSString* _episode;  // "S01E02", from Netflix's title label

    NXSubtitles* _subtitles;
    NSString* _subtitleName;
    double _delay;
    BOOL _loading;
    NSURL* _folder;   // the current show's episode folder (opened for access)
    NSString* _show;  // the show playing, from Netflix's Now Playing info
    NSMutableDictionary<NSString*, NSURL*>* _openFolders;  // show : opened folder
    NSString* _nowPlayingLog;
    NSUInteger _loadToken;       // a load finishing after the show changed is dropped
    CFTimeInterval _loadedAt;
    NSString* _lengthChecked;    // file | item already compared with the episode length
    NXPick _picking;

    NXPan _pan;
    double _panStart;
    double _panTarget;
    long _panBucket;
    CFTimeInterval _lastPreview;
    float _rateBeforeHold;
    int _misses;
    CGFloat _touchX;                // where the one-finger swipe's finger first touched (window)
    NSTimeInterval _timelineTouch;  // the touch _onTimeline answers for
    BOOL _onTimeline;
    BOOL _swipeOnRow;               // the one-finger swipe's finger landed on the timeline's row
    __weak AVPlayerItem* _seenItem;  // for the log: the item last playing
    CFTimeInterval _memoryAt;
}

+ (instancetype)shared {
    static NXController* controller;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        controller = [NXController new];
    });
    return controller;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _subtitles = [NXSubtitles new];
        [self watchFrames:_subtitles];
        _netflixSubtitleLayers = [NSHashTable weakObjectsHashTable];
        _netflixVolumeViews = [NSHashTable weakObjectsHashTable];
        _zoom = [NXZoom new];
        _shifted = [NSHashTable weakObjectsHashTable];
        _rate = 1;
        _gridPhase = NAN;
        _openFolders = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)start {
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(becameActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(resignedActive) name:UIApplicationWillResignActiveNotification object:nil];
    // Only for the log: whether the app was left by hand or just stopped.
    [center addObserver:self selector:@selector(logAppState:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(logAppState:) name:UIApplicationWillTerminateNotification object:nil];
    [center addObserver:self selector:@selector(logAppState:) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    [self becameActive];
    _pipWatch = [NSTimer timerWithTimeInterval:kScanInterval target:self selector:@selector(watchPiP) userInfo:nil
                                       repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_pipWatch forMode:NSRunLoopCommonModes];
}

- (void)logAppState:(NSNotification*)note {
    NXLog(@"app: %@; %@", note.name, NXMemory());
}

// Which item is playing and how much memory there is, so a log that stops short
// shows what was going on.
- (void)noteItem {
    AVPlayerItem* item = self.player.currentItem;
    CFTimeInterval now = CACurrentMediaTime();
    if (item != _seenItem) {
        _seenItem = item;
        _memoryAt = now;
        NXLog(@"playing item is now %p; %@", item, NXMemory());
    } else if (now - _memoryAt >= kMemoryInterval) {
        _memoryAt = now;
        NXLog(@"playing at %.0f s; %@", CMTimeGetSeconds(self.player.currentTime), NXMemory());
    }
}

- (void)becameActive {
    NXLog(@"app: active");
    [_scanTimer invalidate];
    _scanTimer = [NSTimer scheduledTimerWithTimeInterval:kScanInterval
                                                  target:self
                                                selector:@selector(scan)
                                                userInfo:nil
                                                 repeats:YES];
    _displayLink.paused = NO;
}

- (void)resignedActive {
    NXLog(@"app: inactive");
    [_scanTimer invalidate];
    _scanTimer = nil;
    _displayLink.paused = YES;
}

#pragma mark - Finding the player

- (NSArray<UIWindow*>*)windows {
    NSMutableArray* windows = [NSMutableArray array];
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] && scene.activationState == UISceneActivationStateForegroundActive) {
            [windows addObjectsFromArray:((UIWindowScene*)scene).windows];
        }
    }
    if (_menuWindow) {
        [windows removeObject:_menuWindow];
    }
    for (UIWindow* window in windows.copy) {
        if (NXPiPIsHostedWindow(window)) {
            [windows removeObject:window];  // the floating picture is not a player to attach to
        }
    }
    return windows;
}

- (void)collectPlayerLayers:(CALayer*)layer into:(NSMutableArray<AVPlayerLayer*>*)found depth:(int)depth {
    if (!layer || layer.hidden || depth > 40) {
        return;
    }
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        AVPlayerLayer* playerLayer = (AVPlayerLayer*)layer;
        if (playerLayer.player && playerLayer.bounds.size.width > 200) {
            [found addObject:playerLayer];
        }
    }
    for (CALayer* sub in layer.sublayers.copy) {
        [self collectPlayerLayers:sub into:found depth:depth + 1];
    }
}

- (void)scan {
    NSMutableArray<AVPlayerLayer*>* found = [NSMutableArray array];
    for (UIWindow* window in [self windows]) {
        if (!window.hidden) {
            [self collectPlayerLayers:window.layer into:found depth:0];
        }
    }
    AVPlayerLayer* best = nil;
    for (AVPlayerLayer* layer in found) {
        if (![self fillsScreen:layer]) {
            continue;  // previews on the Home screen and in title pages
        }
        CGFloat area = layer.bounds.size.width * layer.bounds.size.height;
        if (!best || area > best.bounds.size.width * best.bounds.size.height) {
            best = layer;
        }
    }
    if (best != _playerLayer) {
        [self detach];
        if (best) {
            [self attach:best];
        }
    }
    [self lookAtNetflixViews];
    if (!best) {
        [self diagnoseIfStuck];
        return;
    }
    [self findNetflixSubtitleLayers];
    [self releaseNetflixVolumeViews];
    [self placeMenuButton];
    [self checkLength];
    [self noteItem];
    NXQualityLogItem(self.player.currentItem, sStreamDiagnostics);
    if (sStreamDiagnostics) {
        NXTimingProbeItem(self.player.currentItem, _show, _episode);
    }
    if (_matchOutput && self.player.currentItem != _matchItem) {
        [self finishMatch:@"the episode changed"];
    }
    [self updateStats];
}

// The real player is a landscape screen filled edge to edge in one direction (a 16:9
// episode leaves bars at the sides of a taller screen); trailers on the Home screen
// and title pages are portrait cards.
- (BOOL)fillsScreen:(AVPlayerLayer*)layer {
    UIView* view = [self viewOwningLayer:layer];
    UIWindow* window = view.window;
    if (!window) {
        return NO;
    }
    CGSize screen = window.bounds.size;
    if (screen.width <= screen.height) {
        return NO;
    }
    // (as Netflix lays it out: a zoom must not make it stop counting as the player)
    CGRect frame = [view.layer convertRect:NXUnzoomed(layer.bounds, layer, view.layer) toLayer:window.layer];
    CGRect visible = CGRectIntersection(frame, window.bounds);
    BOOL edgeToEdge = visible.size.width >= screen.width * 0.9 || visible.size.height >= screen.height * 0.9;
    BOOL large = visible.size.width * visible.size.height >= screen.width * screen.height * 0.5;
    return edgeToEdge && large;
}

// Logs big layers once, if a landscape (likely player) screen shows no AVPlayerLayer.
- (void)diagnoseIfStuck {
    UIWindow* key = [self windows].firstObject;
    if (!key || key.bounds.size.width <= key.bounds.size.height) {
        _misses = 0;
        return;
    }
    if (++_misses != 20) {
        return;
    }
    NSMutableSet* names = [NSMutableSet set];
    NSMutableArray* stack = [NSMutableArray arrayWithObject:key.layer];
    while (stack.count && names.count < 60) {
        CALayer* layer = stack.lastObject;
        [stack removeLastObject];
        if (layer.bounds.size.width > key.bounds.size.width * 0.5) {
            [names addObject:NSStringFromClass(layer.class)];
        }
        [stack addObjectsFromArray:layer.sublayers ?: @[]];
    }
    NXLog(@"no AVPlayerLayer on a landscape screen; large layers: %@", [names.allObjects componentsJoinedByString:@", "]);
}

- (UIView*)viewOwningLayer:(CALayer*)layer {
    for (CALayer* l = layer; l; l = l.superlayer) {
        if ([l.delegate isKindOfClass:UIView.class]) {
            return (UIView*)l.delegate;
        }
    }
    return nil;
}

- (void)attach:(AVPlayerLayer*)playerLayer {
    UIView* host = [self viewOwningLayer:playerLayer];
    if (!host.window) {
        return;
    }
    _playerLayer = playerLayer;
    _host = host;
    _attachedAt = CACurrentMediaTime();
    _episode = nil;
    _show = nil;
    NXLog(@"player found: %@ in %@ (%@)", NSStringFromClass(playerLayer.class), NSStringFromClass(host.class),
          NSStringFromClass(playerLayer.player.class));

    _subtitleLayer = [CALayer layer];
    _subtitleLayer.contentsGravity = kCAGravityResize;
    // No implicit fades or slides when the picture or its place changes.
    _subtitleLayer.actions = @{
        @"contents" : NSNull.null,
        @"bounds" : NSNull.null,
        @"position" : NSNull.null,
        kCAOnOrderIn : NSNull.null,
        kCAOnOrderOut : NSNull.null,
    };
    [host.layer addSublayer:_subtitleLayer];
    [_zoom attach:playerLayer host:host];

    UIWindow* window = host.window;
    UILayoutGuide* safe = window.safeAreaLayoutGuide;

    // HUD: centred, just under the top edge.
    _hud = [NXHUD new];
    [window addSubview:_hud];
    [NSLayoutConstraint activateConstraints:@[
        [_hud.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
        [_hud.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
    ]];

    // An off-screen volume view, to set the system volume from a swipe. It joins the
    // window only around a swipe (borrowVolumeViewFor:).
    _volumeView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-2000, -2000, 10, 10)];
    _volumeView.alpha = 0.01;

    [self installGesturesOn:window];

    _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];

    if (![NSUserDefaults.standardUserDefaults boolForKey:kHintKey]) {
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:kHintKey];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self->_hud showTitle:@"Fansub subtitles" image:@"captions.bubble.fill" fraction:-1
                             left:@"top-right button" right:nil hold:NO];
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self logScreen];
    });
}

- (void)detach {
    if (_displayLink) {
        NXLog(@"player closed; %@", NXMemory());
    }
    [self setNetflixSubtitlesHidden:NO];
    [self closeMenu];
    [self removeMenuButton];
    [self showNetflixControls];
    if (_matchOutput) {
        [self finishMatch:@"the player closed"];
    }
    [_stats removeFromSuperview];
    if (!_pipTimer) {  // (picture in picture still needs Netflix's subtitles off)
        _legibleItem = nil;
        _legibleBefore = nil;
        _legibleCleared = NO;
    }
    [_displayLink invalidate];
    _displayLink = nil;
    [_zoom detach];
    [_subtitleLayer removeFromSuperlayer];
    _subtitleLayer = nil;
    [_hud removeFromSuperview];
    _hud = nil;
    [_volumeView removeFromSuperview];
    _volumeView = nil;
    for (UIView* v in _netflixVolumeViews.allObjects) {
        v.hidden = NO;
    }
    [_netflixVolumeViews removeAllObjects];
    for (UIGestureRecognizer* g in _gestures) {
        [g.view removeGestureRecognizer:g];
    }
    _gestures = nil;
    _swipe = nil;
    _pinch = nil;
    _drag = nil;
    _playerLayer = nil;
    _host = nil;
    _exclusive = nil;
    _pan = NXPanNone;
}

#pragma mark - Netflix's views (looked at, not changed)


static NSString* NXTextOf(UIView* v) {
    if ([v isKindOfClass:UILabel.class]) {
        UILabel* label = (UILabel*)v;
        return label.text ?: label.attributedText.string;
    }
    if ([v isKindOfClass:UIButton.class]) {
        return ((UIButton*)v).currentTitle ?: v.accessibilityLabel;
    }
    return v.accessibilityLabel;
}

static BOOL NXVisible(UIView* v) {
    if (!v.window) {
        return NO;
    }
    for (UIView* u = v; u; u = u.superview) {
        if (u.hidden || u.alpha < 0.05) {
            return NO;
        }
    }
    return YES;
}

static BOOL NXDrawsOwnText(UIView* v) {
    NSString* name = NSStringFromClass(v.class);
    return [name rangeOfString:@"Hosting"].location != NSNotFound || [name rangeOfString:@"SwiftUI"].location != NSNotFound;
}

// Accessibility elements (recursively) of a view that draws its own text.
static void NXCollectElements(id container, UIView* owner, UIWindow* window, NSMutableArray<NXItem*>* items, int depth) {
    if (depth > 8 || items.count > 1500) {
        return;
    }
    NSArray* elements = [container respondsToSelector:@selector(accessibilityElements)] ? [container accessibilityElements] : nil;
    for (id e in elements) {
        if ([e isKindOfClass:UIView.class]) {
            continue;  // views are walked on their own
        }
        NSString* label = [e respondsToSelector:@selector(accessibilityLabel)] ? [e accessibilityLabel] : nil;
        if (label.length) {
            CGRect screen = [e accessibilityFrame];
            NXItem* item = [NXItem new];
            item.text = label;
            item.frame = [window convertRect:screen fromCoordinateSpace:window.screen.coordinateSpace];
            item.view = owner;
            item.element = e;
            [items addObject:item];
        }
        NXCollectElements(e, owner, window, items, depth + 1);
    }
}

// Every visible piece of text in the app's foreground windows.
- (NSArray<NXItem*>*)screenItems {
    NSMutableArray<NXItem*>* items = [NSMutableArray array];
    for (UIWindow* window in [self windows]) {
        if (window.hidden) {
            continue;
        }
        NSMutableArray<UIView*>* stack = [NSMutableArray arrayWithObject:window];
        NSUInteger visited = 0;
        while (stack.count && visited < 6000) {
            UIView* v = stack.lastObject;
            [stack removeLastObject];
            visited++;
            if (v == _hud || v == _volumeView || v == _menuButton || v.hidden || v.alpha < 0.05) {
                continue;
            }
            if ([v isKindOfClass:UILabel.class] || [v isKindOfClass:UIButton.class]) {
                NSString* text = NXTextOf(v);
                if (text.length) {
                    NXItem* item = [NXItem new];
                    item.text = text;
                    item.frame = [v convertRect:v.bounds toView:window];
                    item.view = v;
                    [items addObject:item];
                }
            } else if (NXDrawsOwnText(v) && v.bounds.size.width > 100) {
                NXCollectElements(v, v, window, items, 0);
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    return items;
}

// One look at the screen: Netflix's Audio & Subtitles screen (its "Audio" and
// "Subtitles" headings) gets our list; the "S1:E2" title names the episode.
- (void)lookAtNetflixViews {
    static NSRegularExpression* episodePattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        episodePattern = [NSRegularExpression regularExpressionWithPattern:@"\\bS(\\d+)\\s*:\\s*E(\\d+)\\b" options:0 error:nil];
    });
    NSArray<NXItem*>* items = [self screenItems];
    NXItem* audio = nil;
    NXItem* subtitles = nil;
    NSString* episode = nil;
    for (NXItem* item in items) {
        NSString* text = [item.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!audio && [text caseInsensitiveCompare:@"Audio"] == NSOrderedSame) {
            audio = item;
        } else if (!subtitles && [text caseInsensitiveCompare:@"Subtitles"] == NSOrderedSame) {
            subtitles = item;
        }
        if (!episode) {
            NSTextCheckingResult* m = [episodePattern firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
            if (m) {
                episode = [NSString stringWithFormat:@"S%02ldE%02ld",
                                                     (long)[text substringWithRange:[m rangeAtIndex:1]].integerValue,
                                                     (long)[text substringWithRange:[m rangeAtIndex:2]].integerValue];
            }
        }
    }
    [self logScreenItems:items audio:audio subtitles:subtitles];
    if (audio && subtitles) {
        _panelMisses = 0;
        NXItem* close = nil;
        for (NXItem* item in items) {
            if ([item.text hasPrefix:@"Close audio"]) {
                close = item;
                break;
            }
        }
        [self placePanelWithAudio:audio subtitles:subtitles close:close];
    } else if (_panelRoot && ++_panelMisses >= 3) {
        // Netflix's whole player is one SwiftUI view, so our list would otherwise
        // stay on the player after the Audio & Subtitles screen closes. (Three misses:
        // SwiftUI sometimes reports its text a moment late.)
        [self removePanel];
    }
    BOOL episodeChanged = episode && ![episode isEqualToString:_episode];
    if (episodeChanged) {
        NXLog(@"Netflix shows %@", episode);
        _episode = episode;
    }
    NSString* show = _playerLayer ? [self nowPlayingShow] : nil;
    BOOL showChanged = show && ![show isEqualToString:_show];
    if (showChanged) {
        NXLog(@"show: %@", show);
        _show = show;
        [self adoptOldBindingsForShow:show];
    }
    if ((episodeChanged || showChanged) && _playerLayer) {
        [self loadForShow];
    }
}

// For the debug log: whenever a screen mentioning Audio or Subtitles shows up,
// what text it has and how it is drawn.
- (void)logScreenItems:(NSArray<NXItem*>*)items audio:(NXItem*)audio subtitles:(NXItem*)subtitles {
    BOOL interesting = NO;
    for (NXItem* item in items) {
        if ([item.text rangeOfString:@"Subtitle" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [item.text isEqualToString:@"Audio"]) {
            interesting = YES;
            break;
        }
    }
    if (!interesting) {
        return;
    }
    NSMutableArray* parts = [NSMutableArray array];
    for (NXItem* item in items) {
        if (parts.count >= 40) {
            break;
        }
        [parts addObject:[NSString stringWithFormat:@"%@[%@%@]", [item.text substringToIndex:MIN(item.text.length, 24)],
                                                    NSStringFromClass(item.view.class), item.element ? @" ax" : @""]];
    }
    if (subtitles) {
        NSMutableArray* column = [NSMutableArray array];
        for (NXItem* item in items) {
            if (CGRectGetMinX(item.frame) >= CGRectGetMinX(subtitles.frame) - 30 &&
                CGRectGetMinY(item.frame) > CGRectGetMaxY(subtitles.frame) - 4) {
                [column addObject:[NSString stringWithFormat:@"%@[%@%@]", item.text, NSStringFromClass([item.element class] ?: item.view.class),
                                                             item.element ? @" ax" : @""]];
            }
        }
        [parts insertObject:[NSString stringWithFormat:@"SUBTITLE COLUMN: %@", column.count ? [column componentsJoinedByString:@", "] : @"(nothing exposed)"]
                    atIndex:0];
    }
    NSString* summary = [NSString stringWithFormat:@"audio=%@ subtitles=%@ :: %@", audio ? @"yes" : @"no",
                                                   subtitles ? @"yes" : @"no", [parts componentsJoinedByString:@" | "]];
    if (![summary isEqualToString:_lastScreenLog]) {
        _lastScreenLog = summary;
        NXLog(@"screen: %@", summary);
    }
}

// The view a view controller shows, holding `view` (our list goes there, so it sits
// on Netflix's screen whatever draws that screen's contents).
static UIView* NXControllerViewHolding(UIView* view) {
    for (UIView* v = view; v; v = v.superview) {
        if ([v.nextResponder isKindOfClass:UIViewController.class] && !NXDrawsOwnText(v)) {
            return v;
        }
    }
    return view.window;
}

- (void)removePanel {
    [_netflixPick.view removeGestureRecognizer:_netflixPick];
    _netflixPick = nil;
    _panelRoot = nil;
    _panelMisses = 0;
}

// Remembers where Netflix's Audio & Subtitles screen and its Subtitles column are,
// so picking a Netflix language there switches the fansub track off.
- (void)placePanelWithAudio:(NXItem*)audio subtitles:(NXItem*)subtitles close:(NXItem*)close {
    UIView* root = NXControllerViewHolding(audio.view);
    if (!root || !root.window) {
        return;
    }
    _panelRoot = root;
    _subtitlesHeading = [root convertRect:subtitles.frame fromView:root.window];
    _closeButton = close ? CGRectInset([root convertRect:close.frame fromView:root.window], -12, -12) : CGRectZero;
    if (_netflixPick.view != root) {
        [_netflixPick.view removeGestureRecognizer:_netflixPick];
        _netflixPick = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(netflixListTapped:)];
        _netflixPick.cancelsTouchesInView = NO;
        _netflixPick.delaysTouchesEnded = NO;
        _netflixPick.delegate = self;
        [root addGestureRecognizer:_netflixPick];
    }
}

- (void)refreshPanel {
    if (!_menu) {
        return;
    }
    _menu.trackName = _subtitles.loaded ? _subtitleName : nil;
    _menu.trackOn = [self trackOn];
    _menu.delay = _delay;
    _menu.folderName = _folder.lastPathComponent;
    _menu.showName = _show;
    _menu.matching = _matchOutput != nil;
    _menu.matchStatus = _matchOutput
                            ? [NSString stringWithFormat:@"Listening… %lu lines", (unsigned long)_matchCues.count]
                            : (_lastMatch ? [NSString stringWithFormat:@"Last: %@", [_lastMatch summary]] : nil);
    _menu.statsOn = [NSUserDefaults.standardUserDefaults boolForKey:kStatsKey];
    _menu.fullQualityOn = [NSUserDefaults.standardUserDefaults boolForKey:NXFullQualityKey];
    _menu.streamDiagnosticsOn = [NSUserDefaults.standardUserDefaults boolForKey:kStreamDiagnosticsKey];
    [_menu refresh];
}

#pragma mark - Switching between the fansub track and Netflix's

- (BOOL)hasFansub {
    return _subtitles.loaded;
}

- (NSString*)fansubTrackTitle {
    NSString* name = _subtitleName.stringByDeletingPathExtension;
    if (!_subtitles.loaded || !name.length) {
        return @"Fansub Subtitles";
    }
    return [NSString stringWithFormat:@"Fansub: %@", name];
}

- (BOOL)trackOn {
    return _subtitles.loaded && ![NSUserDefaults.standardUserDefaults boolForKey:kOffKey];
}

- (void)setTrackOn:(BOOL)on {
    [NSUserDefaults.standardUserDefaults setBool:!on forKey:kOffKey];
    if (!on) {
        _subtitleLayer.contents = nil;
    }
    [self setNetflixSubtitlesHidden:[self trackOn]];
    [self applyNetflixSubtitleSelection];
    [self refreshPanel];
}

// While the fansub track is on, Netflix's own subtitles are switched off in the
// player (no option in the item's legible group), so Netflix neither loads nor draws
// them; Netflix's earlier choice comes back when the fansub goes off, unless the
// user picked another language meanwhile. Hiding Netflix's subtitle layers stays
// as a backup. Checked every few frames: a new episode is a new item, and Netflix
// may pick a subtitle again by itself.
- (void)applyNetflixSubtitleSelection {
    [self applyNetflixSubtitleSelectionTo:self.player.currentItem];
}

- (void)applyNetflixSubtitleSelectionTo:(AVPlayerItem*)item {
    if (!item || _matchOutput) {  // a timing match is listening to Netflix's subtitles
        return;
    }
    if (item != _legibleItem) {
        _legibleItem = item;
        _legibleBefore = nil;
        _legibleCleared = NO;
    }
    AVAsset* asset = item.asset;
    if ([asset statusOfValueForKey:@"availableMediaCharacteristicsWithMediaSelectionOptions" error:nil] !=
        AVKeyValueStatusLoaded) {
        return;  // the next check retries
    }
    AVMediaSelectionGroup* group = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
    if (!group) {
        return;  // no subtitles in this episode
    }
    AVMediaSelectionOption* current = [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:group];
    if ([self trackOn]) {
        if (!current) {
            return;
        }
        if (!_legibleCleared) {
            _legibleBefore = current;
            NXLog(@"Netflix subtitles off in the player (was %@)", current.displayName);
        }
        [item selectMediaOption:nil inMediaSelectionGroup:group];
        _legibleCleared = YES;
    } else if (_legibleCleared) {
        if (!current && _legibleBefore && [group.options containsObject:_legibleBefore]) {
            [item selectMediaOption:_legibleBefore inMediaSelectionGroup:group];
            NXLog(@"Netflix subtitles restored (%@)", _legibleBefore.displayName);
        }
        _legibleCleared = NO;
        _legibleBefore = nil;
    }
}

// A tap on a row of Netflix's own subtitle list: a language switches the fansub
// track off (like picking another track); Netflix's "Off" leaves it on.
- (void)netflixListTapped:(UITapGestureRecognizer*)tap {
    UIView* root = _panelRoot;
    if (!root) {
        return;
    }
    CGPoint p = [tap locationInView:root];
    if (CGRectContainsPoint(_closeButton, p)) {
        [self removePanel];  // Netflix's X: the screen is closing
        return;
    }
    if (![self trackOn] || NXNativeRowShown()) {
        return;  // with the native row in the list, its tap hook switches tracks
    }
    CGRect h = _subtitlesHeading;
    if (p.x < CGRectGetMinX(h) - 30 || p.y < CGRectGetMaxY(h)) {
        return;  // not in the Subtitles column
    }
    NSString* text = [self subtitleRowAt:p in:root].text;
    if (!text.length || [text isEqualToString:@"Off"] || [text hasPrefix:@"Fansub"]) {
        // (The native fansub row handles its own taps.)
        return;
    }
    NXLog(@"Netflix subtitle picked: %@; fansub track off", text);
    [self setTrackOn:NO];
    [NXHaptics tick];
}

// The Subtitles-column row (text item) at a point, in root coordinates.
- (NXItem*)subtitleRowAt:(CGPoint)p in:(UIView*)root {
    NXItem* best = nil;
    CGFloat bestDistance = CGFLOAT_MAX;
    for (NXItem* item in [self screenItems]) {
        CGRect f = [root convertRect:item.frame fromView:root.window];
        if (CGRectGetMinX(f) < CGRectGetMinX(_subtitlesHeading) - 30 || CGRectGetMinY(f) < CGRectGetMaxY(_subtitlesHeading) - 4) {
            continue;
        }
        CGFloat distance = fabs(CGRectGetMidY(f) - p.y);
        if (distance < 30 && distance < bestDistance) {
            best = item;
            bestDistance = distance;
        }
    }
    return best;
}

- (void)logScreen {
    UIWindow* window = _host.window;
    if (!window) {
        return;
    }
    NSMutableArray* texts = [NSMutableArray array];
    NSMutableArray<UIView*>* stack = [NSMutableArray arrayWithObject:window];
    while (stack.count && texts.count < 60) {
        UIView* v = stack.lastObject;
        [stack removeLastObject];
        NSString* text = NXTextOf(v);
        if (text.length && ![texts containsObject:text]) {
            [texts addObject:[text substringToIndex:MIN(text.length, 40)]];
        }
        [stack addObjectsFromArray:v.subviews];
    }
    NXLog(@"player screen texts: %@", [texts componentsJoinedByString:@" | "]);
    NXLog(@"Netflix subtitle layers: %lu", (unsigned long)_netflixSubtitleLayers.count);
}

// Netflix's own subtitles are drawn in layers named like FigSubtitleCALayer near
// the player layer. They are made transparent while our file is showing.
- (void)findNetflixSubtitleLayers {
    UIView* host = _host;
    CALayer* root = host.superview.layer ?: host.layer;
    NSMutableArray<CALayer*>* stack = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (stack.count && visited < 3000) {
        CALayer* l = stack.lastObject;
        [stack removeLastObject];
        visited++;
        if (l == _subtitleLayer) {
            continue;
        }
        NSString* name = NSStringFromClass(l.class);
        if (([name rangeOfString:@"Subtitle"].location != NSNotFound ||
             [name rangeOfString:@"Caption"].location != NSNotFound ||
             [name rangeOfString:@"Legible"].location != NSNotFound) &&
            ![_netflixSubtitleLayers containsObject:l]) {
            [_netflixSubtitleLayers addObject:l];
            NXLog(@"Netflix subtitle layer: %@", name);
        }
        [stack addObjectsFromArray:l.sublayers ?: @[]];
    }
}

- (void)setNetflixSubtitlesHidden:(BOOL)hidden {
    float opacity = hidden ? 0 : 1;
    for (CALayer* l in _netflixSubtitleLayers) {
        if (l.opacity != opacity) {
            l.opacity = opacity;
        }
    }
}

#pragma mark - Frame tick

- (void)tick {
    AVPlayerLayer* playerLayer = _playerLayer;
    UIView* host = _host;
    if (!playerLayer || !host || !_subtitleLayer) {
        return;
    }
    _frame++;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self mirrorMenuButton];
    if (_frame % 6 == 0) {
        [self setNetflixSubtitlesHidden:[self trackOn] || _matchOutput != nil];
        [self applyNetflixSubtitleSelection];
    }
    [_zoom refresh];
    [self drawSubtitles:playerLayer host:host];
    [CATransaction commit];
}

// The item time at which what is drawn now reaches the screen: the display link's
// target time, converted through the item's timebase (as AVPlayerLayer shows video
// for that moment). currentTime instead would draw a refresh or two late.
- (double)displayedItemTime:(AVPlayer*)player {
    AVPlayerItem* item = player.currentItem;
    double now = CMTimeGetSeconds(player.currentTime);
    CMTimebaseRef timebase = item.timebase;
    CADisplayLink* link = _displayLink;
    if (!timebase || !link || link.targetTimestamp <= 0) {
        return now;
    }
    CMTime host = CMTimeMakeWithSeconds(link.targetTimestamp, 1000000000);
    double shown = CMTimeGetSeconds(CMSyncConvertTime(host, CMClockGetHostTimeClock(), timebase));
    if (!isfinite(shown) || fabs(shown - now) > 0.5) {
        return now;
    }
    if (!_loggedDisplayLead && player.rate > 0) {
        _loggedDisplayLead = YES;
        NXLog(@"render clock: drawing %.1f ms ahead of currentTime (display link target, %.0f Hz)", (shown - now) * 1000,
              link.duration > 0 ? 1 / link.duration : 0);
    }
    return shown;
}

// The video's frame duration (s). Netflix's tracks report no nominal rate, so it is
// measured (NXFrameRate.h); 23.976 fps until a standard rate has settled.
- (double)frameDuration {
    AVPlayerItem* item = self.player.currentItem;
    if (item && item == _frameItem && _frameCached > 0) {
        return _frameCached;
    }
    if (item != _frameItem) {
        _frameItem = item;
        _frameCached = 0;
        _rateMeter = (NXRateMeter){ 0 };
    }
    NSString* source = nil;
    double frame = [self frameDurationOf:item source:&source];
    if (frame > 0) {
        _frameCached = frame;
        NXLog(@"frame rate: %.3f fps (%@)", 1 / frame, source);
        return frame;
    }
    return 1001.0 / 24000;
}

// 0 while not known yet.
- (double)frameDurationOf:(AVPlayerItem*)item source:(NSString* __autoreleasing*)source {
    for (AVPlayerItemTrack* track in item.tracks) {
        if (![track.assetTrack.mediaType isEqualToString:AVMediaTypeVideo]) {
            continue;
        }
        double nominal = track.assetTrack.nominalFrameRate;
        if (nominal > 1) {
            *source = @"nominal";
            double standard = NXStandardRate(nominal);
            return 1 / (standard > 0 ? standard : nominal);
        }
        if (fabsf(self.player.rate - 1) > 0.01f) {  // paused or another speed: the readings don't count
            NXRateMeterInterrupt(&_rateMeter);
            return 0;
        }
        unsigned closed = _rateMeter.windows;
        double fps = NXRateMeterAdd(&_rateMeter, track.currentVideoFrameRate);
        if (fps > 0) {
            *source = [NSString stringWithFormat:@"measured %.2f, settled after %u windows", _rateMeter.average,
                                                 _rateMeter.windows];
            return 1 / fps;
        }
        if (_rateMeter.windows != closed && _rateMeter.windows <= 5) {
            NXLog(@"frame rate: not settled, window %u averaged %.2f fps (23.976 used meanwhile)", _rateMeter.windows,
                  _rateMeter.average);
        }
        return 0;
    }
    return 0;
}

// Where Netflix's frames sit on the grid; learned from a frame step (exact frame times).
- (void)learnFrameGridAt:(double)t source:(NSString*)source {
    double frame = [self frameDuration];
    if (!isfinite(t)) {
        return;
    }
    double phase = fmod(t, frame);
    if (phase < 0) {
        phase += frame;
    }
    if (frame - phase < 0.0005) {
        phase = 0;
    }
    if (isnan(_gridPhase) || fabs(phase - _gridPhase) > 0.0005) {
        NXLog(@"frame grid: %@ at %.4f s, phase %.1f ms of %.2f ms%@", source, t, phase * 1000, frame * 1000,
              isnan(_gridPhase) ? @"" : [NSString stringWithFormat:@" (was %.1f ms, %@)", _gridPhase * 1000, _gridSource]);
    }
    _gridPhase = phase;
    _gridSource = source;
}

// A frame the renderer finished: shown at once rather than at the next tick.
- (void)watchFrames:(NXSubtitles*)subtitles {
    _waitSince = 0;
    __weak NXController* weakSelf = self;
    subtitles.onFrameReady = ^{
        NXController* me = weakSelf;
        if (me && me->_pipTimer) {
            [me drawPiP];
            return;
        }
        AVPlayerLayer* playerLayer = me ? me->_playerLayer : nil;
        UIView* host = me ? me->_host : nil;
        if (!playerLayer || !host || !me->_subtitleLayer) {
            return;
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [me drawSubtitles:playerLayer host:host];
        [CATransaction commit];
    };
}

// Every 10 s, if drawing had to wait: how often, how long, and the slowest render.
- (void)reportDrawing {
    CFTimeInterval now = CACurrentMediaTime();
    if (now < _drawReportAt) {
        return;
    }
    _drawReportAt = now + 10;
    NSString* slowest = [_subtitles takeSlowestRender];
    if (_waits) {
        NXLog(@"subtitle drawing: %lu frames waited for the renderer in the last 10 s (longest %.0f ms); slowest render %@",
              (unsigned long)_waits, _longestWait, slowest ?: @"–");
    } else if (slowest && slowest.doubleValue >= 20) {  // the text starts with the milliseconds
        NXLog(@"subtitle drawing: no waits; slowest render %@ (drawn ahead, so it didn't show late)", slowest);
    }
    _waits = 0;
    _longestWait = 0;
}

// The subtitle layer stays the last of the player view's sublayers, and goes back
// when Netflix has replaced them.
- (void)keepSubtitleLayerOn:(CALayer*)root {
    if (_subtitleLayer.superlayer != root) {
        if (_layerReturns++ < 20) {
            NXLog(@"Netflix replaced its player view's layers; subtitle layer put back");
        }
        [root addSublayer:_subtitleLayer];
    } else if (root.sublayers.lastObject != _subtitleLayer) {
        [root addSublayer:_subtitleLayer];  // moves it to the front
    }
}

- (void)drawSubtitles:(AVPlayerLayer*)playerLayer host:(UIView*)host {
    [self keepSubtitleLayerOn:host.layer];
    // (A player layer Netflix has taken out has no place on screen; the next scan
    // finds the one that replaced it.)
    // (In picture in picture the subtitles are in the floating window instead.)
    if (_pipTimer || ![self trackOn] || !playerLayer.superlayer) {
        _waitSince = 0;
        if (_subtitleLayer.contents) {
            _subtitleLayer.contents = nil;
        }
        return;
    }
    CGRect video = playerLayer.videoRect;
    if (CGRectIsEmpty(video)) {
        video = playerLayer.bounds;
    }
    // The picture where it appears (zoom included), and the part of it on screen: the
    // image covers that part, so a cut-off picture keeps the dialogue in view.
    CGRect shown = [_zoom shown:NXUnzoomed(video, playerLayer, host.layer)];
    CGRect screen = [_zoom screen];
    CGRect canvas = shown;
    if (!CGRectIsNull(screen) && !CGRectContainsRect(CGRectInset(screen, -1, -1), shown) &&
        !CGRectIsEmpty(CGRectIntersection(shown, screen))) {
        canvas = CGRectIntersection(shown, screen);
    }
    CGRect frame = [_zoom sublayerFrameFor:canvas];
    if (!CGRectEqualToRect(_subtitleLayer.frame, frame)) {
        _subtitleLayer.frame = frame;
    }
    AVPlayerItem* item = playerLayer.player.currentItem;
    if (item && item.presentationSize.width > 0) {
        _subtitles.videoSize = item.presentationSize;
    }
    double now = [self displayedItemTime:playerLayer.player];
    if (!isfinite(now)) {
        return;
    }
    // Drawn for the frame on screen, like mpv draws for each video frame: an event then
    // switches exactly with Netflix's frame instead of up to half a frame early. The
    // small extra matches NXSync's snap tolerance, so an event timed just past its frame
    // still shows on it.
    double frameLength = [self frameDuration];
    now = NXFrameShowingAt(now, frameLength, isnan(_gridPhase) ? 0 : _gridPhase) + frameLength * 0.05;
    CGFloat scale = MIN(UIScreen.mainScreen.scale, kMaxRenderScale);
    CGSize pixels = CGSizeMake(floor(canvas.size.width * scale), floor(canvas.size.height * scale));
    CGRect picture = CGRectMake(0, 0, pixels.width, pixels.height);
    if (!CGRectEqualToRect(canvas, shown)) {
        picture = CGRectMake((shown.origin.x - canvas.origin.x) * scale, (shown.origin.y - canvas.origin.y) * scale,
                             shown.size.width * scale, shown.size.height * scale);
    }
    BOOL ready = NO;
    CGImageRef image = [_subtitles copyImageAt:now * _rate - _delay pixels:pixels picture:picture ready:&ready];
    if (ready) {
        if (_subtitleLayer.contents != (__bridge id)image) {
            _subtitleLayer.contents = (__bridge id)image;
        }
        if (_waitSince > 0) {
            double waited = (CACurrentMediaTime() - _waitSince) * 1000;
            _waits++;
            _longestWait = MAX(_longestWait, waited);
            _waitSince = 0;
        }
    } else if (_waitSince == 0) {
        _waitSince = CACurrentMediaTime();  // the old picture stays until the new one is ready
    }
    if (image) {
        CGImageRelease(image);
    }
    // Playing: the next video frame is rendered while this one shows, so it is ready in time.
    if (playerLayer.player.rate > 0) {
        [_subtitles prepareImageAt:(now + frameLength) * _rate - _delay pixels:pixels picture:picture];
    }
    [self reportDrawing];
}

#pragma mark - Picture in picture

- (void)watchPiP {
    AVPictureInPictureController* active = NXPiPActive();
    if (!active) {
        if (_pipTimer) {
            [self stopPiP];
        }
        return;
    }
    _pipController = active;
    if (!_pipTimer) {
        [self startPiP:active];
    } else if (!_pipWindow) {
        _pipWindow = NXPiPWindow([self pipVideoSize:active]);
        if (_pipWindow) {
            NXLog(@"pip: floating window found late; %@", NXPiPDescribe(active));
        } else if (_pipLookAgainAt > 0 && CACurrentMediaTime() >= _pipLookAgainAt) {
            // iOS may only make the window once the picture is floating.
            _pipLookAgainAt = 0;
            NXLog(@"pip: still no floating window, app %@; %@",
                  UIApplication.sharedApplication.applicationState == UIApplicationStateBackground ? @"in the background" : @"in front",
                  NXPiPDescribe(active));
        }
    }
}

- (CGSize)pipVideoSize:(AVPictureInPictureController*)controller {
    return (controller.playerLayer.player ?: self.player).currentItem.presentationSize;
}

- (void)startPiP:(AVPictureInPictureController*)controller {
    _pipWindow = NXPiPWindow([self pipVideoSize:controller]);
    _pipItem = (controller.playerLayer.player ?: self.player).currentItem;
    _pipFrames = 0;
    _pipLookAgainAt = CACurrentMediaTime() + 3;
    _pipLayer = [CALayer layer];
    _pipLayer.contentsGravity = kCAGravityResize;
    _pipLayer.zPosition = 1000;
    _pipTimer = [NSTimer timerWithTimeInterval:1.0 / 60 target:self selector:@selector(drawPiP) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_pipTimer forMode:NSRunLoopCommonModes];
    _subtitleLayer.contents = nil;
    NXLog(@"pip: on, floating window %@, fansub %@, item %p; %@",
          _pipWindow ? [NSString stringWithFormat:@"found (%@ %@)", NSStringFromClass(_pipWindow.class),
                                                   NSStringFromCGRect(_pipWindow.bounds)]
                     : @"NOT found",
          [self trackOn] ? @"on" : @"off", _pipItem, NXPiPDescribe(controller));
}

- (void)stopPiP {
    [_pipTimer invalidate];
    _pipTimer = nil;
    [_pipLayer removeFromSuperlayer];
    _pipLayer = nil;
    _pipWindow = nil;
    _waitSince = 0;
    NXLog(@"pip: off after %lu refreshes", _pipFrames);
}

// The fansub for the frame now playing, over the picture in iOS's floating window.
// Timers, not the display link: the app is usually in the background here.
- (void)drawPiP {
    AVPlayer* player = _pipController.playerLayer.player ?: self.player;
    UIWindow* window = _pipWindow;
    AVPlayerItem* item = player.currentItem;
    if (!_pipLayer || !window || !item) {
        return;
    }
    if (_pipFrames++ % 30 == 0) {
        [self applyNetflixSubtitleSelectionTo:item];
        if (_pipFrames == 301) {
            NXLog(@"pip: still drawing after 5 s, at %.1f s, layer %@ in a window of %@", CMTimeGetSeconds(player.currentTime),
                  NSStringFromCGRect(_pipLayer.frame), NSStringFromCGRect(window.bounds));
        }
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (_pipLayer.superlayer != window.layer) {
        [window.layer addSublayer:_pipLayer];
    }
    // Another episode started in the floating window: its title cannot be read from
    // there, so the last episode's lines are not shown over it.
    if (![self trackOn] || (_pipItem && item != _pipItem)) {
        _pipLayer.contents = nil;
    } else {
        CGSize picture = item.presentationSize;
        CGRect frame = window.layer.bounds;
        if (picture.width > 0 && picture.height > 0) {
            frame = AVMakeRectWithAspectRatioInsideRect(picture, frame);
            _subtitles.videoSize = picture;
        }
        _pipLayer.frame = frame;
        double now = CMTimeGetSeconds(player.currentTime);
        if (isfinite(now)) {
            double frameLength = _frameCached > 0 ? _frameCached : 1001.0 / 24000;
            now = NXFrameShowingAt(now, frameLength, isnan(_gridPhase) ? 0 : _gridPhase) + frameLength * 0.05;
            CGFloat scale = MIN(UIScreen.mainScreen.scale, kMaxRenderScale);
            CGSize pixels = CGSizeMake(floor(frame.size.width * scale), floor(frame.size.height * scale));
            CGRect whole = CGRectMake(0, 0, pixels.width, pixels.height);
            BOOL ready = NO;
            CGImageRef image = [_subtitles copyImageAt:now * _rate - _delay pixels:pixels picture:whole ready:&ready];
            if (ready && _pipLayer.contents != (__bridge id)image) {
                _pipLayer.contents = (__bridge id)image;
            }
            if (image) {
                CGImageRelease(image);
            }
            if (player.rate > 0) {
                [_subtitles prepareImageAt:(now + frameLength) * _rate - _delay pixels:pixels picture:whole];
            }
        }
    }
    [CATransaction commit];
    [CATransaction flush];  // a background app's changes are not otherwise sent promptly
}

#pragma mark - Loading subtitles

- (NSURL*)storeFolder {
    NSURL* support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask].firstObject;
    NSURL* folder = [support URLByAppendingPathComponent:@"NXSubs/Current" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

// Loads off the main thread (fansub files with fonts can be 30+ MB), then swaps in.
- (void)loadURL:(NSURL*)url announce:(BOOL)announce {
    _loading = YES;
    NSUInteger token = ++_loadToken;
    if (announce) {
        [_hud showTitle:@"Loading…" image:@"captions.bubble" fraction:-1 left:url.lastPathComponent right:nil hold:YES];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NXSubtitles* fresh = [NXSubtitles new];
        NSString* error = nil;
        BOOL ok = [fresh loadURL:url error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_loading = NO;
            if (token != self->_loadToken) {
                [fresh unload];  // the show or episode changed meanwhile
                return;
            }
            if (!ok) {
                NXLog(@"could not load %@: %@", url.lastPathComponent, error);
                if (announce) {
                    [NXHaptics failure];
                    [self->_hud showTitle:@"Could not load" image:@"exclamationmark.triangle.fill" fraction:-1
                                     left:error right:nil hold:NO];
                }
                return;
            }
            NXSubtitles* old = self->_subtitles;
            self->_subtitles = fresh;
            [self watchFrames:fresh];
            [old unload];
            self->_subtitleName = url.lastPathComponent;
            self->_delay = [self savedDelayFor:self->_subtitleName];
            self->_rate = [self savedRateFor:self->_subtitleName];
            self->_loadedAt = CACurrentMediaTime();
            self->_subtitleLayer.contents = nil;
            [self setNetflixSubtitlesHidden:[self trackOn]];
            [self refreshPanel];
            if (announce) {
                [NXHaptics success];
                [self->_hud showTitle:[self trackOn] ? @"Subtitles on" : @"Subtitles loaded" image:@"captions.bubble.fill" fraction:-1
                                 left:url.lastPathComponent.stringByDeletingPathExtension
                                right:[NSString stringWithFormat:@"%+.2f s", self->_delay]
                                 hold:NO];
            }
        });
    });
}

- (double)savedDelayFor:(NSString*)name {
    NSDictionary* delays = [NSUserDefaults.standardUserDefaults dictionaryForKey:kDelaysKey];
    NSNumber* saved = delays[name];
    // A new file starts from the last delay used: a release is usually off by the
    // same amount on every episode.
    return saved ? saved.doubleValue : [NSUserDefaults.standardUserDefaults doubleForKey:kLastDelayKey];
}

- (double)savedRateFor:(NSString*)name {
    NSNumber* saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:kRatesKey][name];
    return saved.doubleValue > 0.9 && saved.doubleValue < 1.1 ? saved.doubleValue : 1;
}

- (void)saveDelay {
    if (!_subtitleName) {
        return;
    }
    NSMutableDictionary* delays =
        [[NSUserDefaults.standardUserDefaults dictionaryForKey:kDelaysKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    delays[_subtitleName] = @(_delay);
    [NSUserDefaults.standardUserDefaults setObject:delays forKey:kDelaysKey];
    NSMutableDictionary* rates =
        [[NSUserDefaults.standardUserDefaults dictionaryForKey:kRatesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    rates[_subtitleName] = @(_rate);
    [NSUserDefaults.standardUserDefaults setObject:rates forKey:kRatesKey];
    [NSUserDefaults.standardUserDefaults setDouble:_delay forKey:kLastDelayKey];
}

#pragma mark - Subtitle folder (per-episode auto-load)

// Netflix tells iOS what is playing (lock screen, Control Center). The show is its
// album or artist field; the title is the episode.
- (NSString*)nowPlayingShow {
    NSDictionary* info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    if (!info) {
        return nil;
    }
    NSString* title = info[MPMediaItemPropertyTitle];
    NSString* album = info[MPMediaItemPropertyAlbumTitle];
    NSString* artist = info[MPMediaItemPropertyArtist];
    NSString* line = [NSString stringWithFormat:@"title \"%@\", album \"%@\", artist \"%@\"", title, album, artist];
    if (![line isEqualToString:_nowPlayingLog]) {
        _nowPlayingLog = line;
        NXLog(@"Now Playing: %@", line);
    }
    NSRegularExpression* episodeTag = [NSRegularExpression regularExpressionWithPattern:@"\\bS\\d+\\s*:\\s*E\\d+" options:0 error:nil];
    // Netflix 26.7.0 sends title "Netflix - <show>", album "Netflix - S1:E3 “<episode>”".
    NSRegularExpression* brand = [NSRegularExpression regularExpressionWithPattern:@"^\\s*Netflix\\s*[-–:·]\\s*"
                                                                           options:0
                                                                             error:nil];
    NSString* (^clean)(NSString*) = ^NSString*(NSString* text) {
        text = text ?: @"";
        NSString* t = [brand stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@""];
        return [t stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    };
    BOOL (^isEpisode)(NSString*) = ^BOOL(NSString* text) {
        return [episodeTag firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] != nil;
    };
    title = clean(title);
    album = clean(album);
    artist = clean(artist);
    for (NSString* candidate in @[ album, artist ]) {
        if (candidate.length && ![candidate isEqualToString:title] && !isEpisode(candidate)) {
            return candidate;
        }
    }
    if (title.length && !isEpisode(title) && (isEpisode(album) || !album.length)) {
        return title;  // the episode is in the album (or it is a film), so the title is the show
    }
    // A title like "Show: S1:E2 Episode": the part before the episode tag.
    NSTextCheckingResult* m = title ? [episodeTag firstMatchInString:title options:0 range:NSMakeRange(0, title.length)] : nil;
    if (m && m.range.location > 2) {
        NSString* t = [[title substringToIndex:m.range.location]
            stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" :-–·"]];
        if (t.length) {
            return t;
        }
    }
    return nil;
}

// Words of a name that say what it is (not "subs", "season", "1080p", …).
static NSSet<NSString*>* NXNameWords(NSString* name) {
    static NSSet* ignored;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ignored = [NSSet setWithArray:@[
            @"subs", @"subtitles", @"subtitle", @"season", @"iphone", @"part", @"episode", @"episodes", @"with", @"from",
            @"bluray", @"1080p", @"720p", @"2160p", @"english", @"fansub", @"batch", @"complete", @"series", @"netflix"
        ]];
    });
    NSMutableSet* words = [NSMutableSet set];
    for (NSString* w in [name.lowercaseString componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet]) {
        if (w.length >= 4 && ![ignored containsObject:w]) {
            [words addObject:w];
        }
    }
    return words;
}

static BOOL NXNamesMatch(NSString* a, NSString* b) {
    return [NXNameWords(a) intersectsSet:NXNameWords(b)];
}

// Folder and file saved by older versions (not tied to a show) go to the show
// whose name shares a word with theirs ("Dragon Maid S1 subs" → "…Dragon Maid").
- (void)adoptOldBindingsForShow:(NSString*)show {
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    NSData* oldFolder = [defaults dataForKey:kFolderKey];
    if (oldFolder && ![defaults dictionaryForKey:kShowFoldersKey][show]) {
        BOOL stale = NO;
        NSURL* url = [NSURL URLByResolvingBookmarkData:oldFolder options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
        if (url && NXNamesMatch(url.lastPathComponent, show)) {
            NSMutableDictionary* folders = [[defaults dictionaryForKey:kShowFoldersKey] mutableCopy] ?: [NSMutableDictionary dictionary];
            folders[show] = oldFolder;
            [defaults setObject:folders forKey:kShowFoldersKey];
            [defaults removeObjectForKey:kFolderKey];
            NXLog(@"folder %@ is now %@'s", url.lastPathComponent, show);
        }
    }
    NSString* oldFile = [defaults stringForKey:kCurrentKey];
    if (oldFile && ![defaults dictionaryForKey:kShowFilesKey][show] && NXNamesMatch(oldFile, show)) {
        NSURL* from = [[self storeFolder] URLByAppendingPathComponent:oldFile];
        NSURL* to = [[self storeFolderForShow:show] URLByAppendingPathComponent:oldFile];
        [NSFileManager.defaultManager removeItemAtURL:to error:nil];
        if ([NSFileManager.defaultManager moveItemAtURL:from toURL:to error:nil]) {
            NSMutableDictionary* files = [[defaults dictionaryForKey:kShowFilesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
            files[show] = oldFile;
            [defaults setObject:files forKey:kShowFilesKey];
            NXLog(@"imported file %@ is now %@'s", oldFile, show);
        }
        [defaults removeObjectForKey:kCurrentKey];
    }
}

- (NSURL*)storeFolderForShow:(NSString*)show {
    NSString* safe = [[show componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/:\\"]]
        componentsJoinedByString:@"-"];
    NSURL* folder = [[self storeFolder] URLByAppendingPathComponent:safe isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

- (NSURL*)folderForShow:(NSString*)show {
    NSURL* open = _openFolders[show];
    if (open) {
        return open;
    }
    NSMutableDictionary* folders = [[NSUserDefaults.standardUserDefaults dictionaryForKey:kShowFoldersKey] mutableCopy];
    NSData* bookmark = folders[show];
    if (!bookmark) {
        return nil;
    }
    BOOL stale = NO;
    NSURL* url = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
    if (!url || ![url startAccessingSecurityScopedResource]) {
        NXLog(@"%@'s subtitle folder is no longer reachable", show);
        return nil;
    }
    if (stale) {
        NSData* fresh = [url bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
        if (fresh) {
            folders[show] = fresh;
            [NSUserDefaults.standardUserDefaults setObject:folders forKey:kShowFoldersKey];
        }
    }
    _openFolders[show] = url;
    return url;
}

// The fansub for what is playing: the episode's file from the show's folder, else
// the file imported for the show, else nothing (never another show's file).
- (void)loadForShow {
    NSString* show = _show;
    if (!show) {
        if (_subtitles.loaded) {
            NXLog(@"show not known yet: fansub unloaded until Netflix names it");
        }
        _folder = nil;
        [self unloadFansub];
        return;
    }
    _folder = [self folderForShow:show];
    if (_folder) {
        if (!_episode) {
            [self refreshPanel];
            return;
        }
        NSURL* file = [self fileInFolderForEpisode:_episode];
        if (!file) {
            NXLog(@"no file for %@ %@ in %@", show, _episode, _folder.lastPathComponent);
            [self unloadFansub];
            return;
        }
        if (![file.lastPathComponent isEqualToString:_subtitleName] || !_subtitles.loaded) {
            NXLog(@"auto-loading %@ for %@ %@", file.lastPathComponent, show, _episode);
            [self loadURL:file announce:YES];
        }
        return;
    }
    NSString* name = [NSUserDefaults.standardUserDefaults dictionaryForKey:kShowFilesKey][show];
    NSURL* kept = name ? [[self storeFolderForShow:show] URLByAppendingPathComponent:name] : nil;
    if (kept && [NSFileManager.defaultManager fileExistsAtPath:kept.path]) {
        if (![name isEqualToString:_subtitleName] || !_subtitles.loaded) {
            [self loadURL:kept announce:NO];
        }
        return;
    }
    if (_subtitles.loaded) {
        NXLog(@"no fansub for %@", show);
    }
    [self unloadFansub];
}

- (void)unloadFansub {
    _loadToken++;
    if (_subtitles.loaded || _subtitleName) {
        [_subtitles unload];
        _subtitleName = nil;
        _subtitleLayer.contents = nil;
        [self setNetflixSubtitlesHidden:NO];
        [self applyNetflixSubtitleSelection];
    }
    [self refreshPanel];
}

// The episode's file in the show's folder. Files tagged with another season are
// skipped; untagged names ("E02", " - 02") only count in season 1. Netflix numbers
// specials after the last episode (S1:E14 = the OVA after 13 episodes), so a number
// past the last regular file picks the folder's specials (S00Exx, OVA, SP) in order.
- (NSURL*)fileInFolderForEpisode:(NSString*)episode {
    if (!_folder) {
        return nil;
    }
    NSInteger season = [episode substringWithRange:NSMakeRange(1, 2)].integerValue;
    NSInteger number = [episode substringFromIndex:4].integerValue;
    NSRegularExpression* tagged = [NSRegularExpression regularExpressionWithPattern:@"(?i)S(\\d+)\\s*E(\\d+)" options:0 error:nil];
    NSRegularExpression* special = [NSRegularExpression regularExpressionWithPattern:@"(?i)\\b(OVA|OAD|SP|Specials?)\\b" options:0 error:nil];
    NSRegularExpression* loose = [NSRegularExpression
        regularExpressionWithPattern:[NSString stringWithFormat:@"(?i)(?:\\bE|\\bEp?\\.?\\s*|\\s-\\s)0*%ld(?!\\d)", (long)number]
                             options:0
                               error:nil];
    NSSet* types = [NSSet setWithArray:@[ @"ass", @"ssa", @"srt", @"vtt" ]];
    NSArray<NSURL*>* files = [[NSFileManager.defaultManager contentsOfDirectoryAtURL:_folder
                                                           includingPropertiesForKeys:nil
                                                                              options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                error:nil]
        sortedArrayUsingComparator:^NSComparisonResult(NSURL* a, NSURL* b) {
            return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent];
        }];
    NSURL* looseHit = nil;
    NSInteger lastRegular = 0;
    NSMutableArray<NSURL*>* specials = [NSMutableArray array];
    for (NSURL* f in files) {
        NSString* name = f.lastPathComponent;
        if (![types containsObject:name.pathExtension.lowercaseString]) {
            continue;
        }
        NSRange all = NSMakeRange(0, name.length);
        NSTextCheckingResult* tag = [tagged firstMatchInString:name options:0 range:all];
        if (tag) {
            NSInteger s = [name substringWithRange:[tag rangeAtIndex:1]].integerValue;
            NSInteger e = [name substringWithRange:[tag rangeAtIndex:2]].integerValue;
            if (s == 0) {
                [specials addObject:f];
            } else if (s == season) {
                if (e == number) {
                    return f;
                }
                lastRegular = MAX(lastRegular, e);
            }
            continue;  // tagged with another season
        }
        if ([special firstMatchInString:name options:0 range:all]) {
            [specials addObject:f];
            continue;
        }
        if (season == 1 && !looseHit && [loose firstMatchInString:name options:0 range:all]) {
            looseHit = f;
        }
    }
    if (looseHit) {
        return looseHit;
    }
    NSInteger index = number - lastRegular - 1;
    if (lastRegular > 0 && index >= 0 && index < (NSInteger)specials.count) {
        NXLog(@"%@ is past the folder's last episode (E%02ld): using special %@", episode, (long)lastRegular,
              specials[index].lastPathComponent);
        return specials[index];
    }
    return nil;
}

// A file running well past the episode is likely another cut, season or show.
- (void)checkLength {
    double duration = [self duration];
    if (!_subtitles.loaded || duration <= 0 || CACurrentMediaTime() - _loadedAt < 2.5) {
        return;
    }
    NSString* key = [NSString stringWithFormat:@"%@|%p", _subtitleName, self.player.currentItem];
    if ([key isEqualToString:_lengthChecked]) {
        return;
    }
    _lengthChecked = key;
    double over = _subtitles.lastLineEnd - duration;
    NXLog(@"length: Netflix episode %@, fansub's last line %@", NXTime(duration), NXTime(_subtitles.lastLineEnd));
    if (over > 60) {
        [NXHaptics bump];
        [_hud showTitle:@"This file may not match"
                  image:@"exclamationmark.triangle.fill"
               fraction:-1
                   left:_subtitleName.stringByDeletingPathExtension
                  right:[NSString stringWithFormat:@"runs %@ past the end", NXTime(over)]
                   hold:NO];
    }
}

#pragma mark - Gestures

- (void)installGesturesOn:(UIWindow*)window {
    UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)];
    pan.maximumNumberOfTouches = 1;

    UILongPressGestureRecognizer* hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(held:)];
    hold.minimumPressDuration = 0.5;

    _twoTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(twoFingerTapped:)];
    _twoTap.numberOfTouchesRequired = 2;

    _pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinched:)];

    _drag = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragged:)];
    _drag.minimumNumberOfTouches = 2;
    _drag.maximumNumberOfTouches = 2;

    _swipe = pan;
    _gestures = @[ pan, hold, _twoTap, _pinch, _drag ];
    _exclusive = @[ pan, hold ];
    for (UIGestureRecognizer* g in _gestures) {
        g.delegate = self;
        // Once one of ours starts, Netflix's views get touchesCancelled, so a seek
        // or a hold does not also show Netflix's controls when the finger lifts.
        g.cancelsTouchesInView = YES;
        g.delaysTouchesEnded = NO;
        [window addGestureRecognizer:g];
    }
}

// Netflix's taps (show controls, double-tap skip) wait until our swipe / hold has
// failed, which happens as soon as a finger lifts without moving. Netflix's own pinch
// (fit or fill) waits for ours, so only one of them zooms.
- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gesture
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer*)other {
    if ([_gestures containsObject:other] || other.view.window != _host.window) {
        return NO;
    }
    if (gesture == _pinch) {
        return [other isKindOfClass:UIPinchGestureRecognizer.class];
    }
    return [_exclusive containsObject:gesture] && [other isKindOfClass:UITapGestureRecognizer.class];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer*)gesture {
    if (gesture == _swipe) {
        return [self swipeShouldBegin];
    }
    return gesture != _drag || (!_zoom.pinching && [_zoom canDrag]);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gesture shouldReceiveTouch:(UITouch*)touch {
    if (gesture == _netflixPick) {
        return YES;
    }
    NSString* refused = [self whyNotOnThePlayer:gesture touch:touch];
    if (refused) {
        if (gesture == _swipe) {
            [self logSwipeFinger:touch note:[@"ignored, " stringByAppendingString:refused]];
        }
        return NO;
    }
    // A palm resting on the edge of the screen is not one of the two-finger tap's fingers.
    if (gesture == _twoTap && ![self wellOnPicture:touch]) {
        return NO;
    }
    // On Netflix's timeline's row the hold stays off, and the swipe may only become
    // brightness or volume (swipeShouldBegin).
    if (gesture == _swipe) {
        _swipeOnRow = [self onNetflixTimeline:touch];
        _touchX = [touch locationInView:gesture.view].x;
        // In place before a swipe's first change, or iOS shows its pill for it.
        if (nxz_vertical(_touchX, gesture.view.bounds.size.width) == NXZoneVolume) {
            [self borrowVolumeViewFor:kVolumeViewTouch];
        }
        [self logSwipeFinger:touch note:_swipeOnRow ? @"listening (timeline's row: brightness or volume only)" : @"listening"];
        return YES;
    }
    return ![_exclusive containsObject:gesture] || ![self onNetflixTimeline:touch];
}

// Why a finger is not on the player, or nil.
- (NSString*)whyNotOnThePlayer:(UIGestureRecognizer*)gesture touch:(UITouch*)touch {
    UIView* host = _host;
    if (!host || !_playerLayer || host.window != gesture.view) {
        return @"no player in this window";
    }
    if ([self menuOpen]) {
        return @"the Fansub menu is open";  // (no swipes meanwhile)
    }
    // Netflix's buttons, sliders and menus (and our button) keep their touches.
    for (UIView* v = touch.view; v; v = v.superview) {
        if ([v isKindOfClass:UIControl.class] || [v isKindOfClass:UITableView.class] || v == _menu) {
            return [NSString stringWithFormat:@"on a control (%@)", NSStringFromClass(v.class)];
        }
    }
    // Something presented over the player (a menu, our picker) is not the player.
    UIViewController* top = host.window.rootViewController;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    if (![host isDescendantOfView:top.view]) {
        return [NSString stringWithFormat:@"under a presented screen (%@)", NSStringFromClass(top.class)];
    }
    if (!CGRectContainsPoint(host.bounds, [touch locationInView:host])) {
        return [NSString stringWithFormat:@"outside the player view (%@)", NSStringFromCGRect(host.bounds)];
    }
    return nil;
}

// Each finger the one-finger swipe is asked about, and what came of it: a swipe that
// does nothing can then be told apart from one that never reached the tweak.
- (void)logSwipeFinger:(UITouch*)touch note:(NSString*)note {
    CGPoint p = [touch locationInView:_host.window];
    CGSize screen = _host.window.bounds.size;
    NXLog(@"swipe: finger down at %.0f, %.0f of %.0fx%.0f on %@: %@", p.x, p.y, screen.width, screen.height,
          NSStringFromClass(touch.view.class), note);
}

// On the timeline's row only brightness and volume may start; anything else there is
// Netflix's (its scrubbing).
- (BOOL)swipeShouldBegin {
    CGPoint v = [_swipe velocityInView:_host];
    double width = _swipe.view.bounds.size.width;
    BOOL ours = !_swipeOnRow || nxz_swipe_on_row(v.x, v.y, _touchX, width);
    static NSString* const zones[] = { @"middle", @"brightness", @"volume" };
    NXLog(@"swipe: moving %.0f, %.0f pt/s from x %.0f (%@ zone)%@", v.x, v.y, _touchX, zones[nxz_vertical(_touchX, width)],
          ours ? @"" : @": left to Netflix's timeline");
    return ours;
}

// On the picture as it appears (zoom included), and clear of the screen's edges.
- (BOOL)wellOnPicture:(UITouch*)touch {
    UIView* host = _host;
    AVPlayerLayer* playerLayer = _playerLayer;
    CGRect video = playerLayer.videoRect;
    if (CGRectIsEmpty(video)) {
        video = playerLayer.bounds;
    }
    CGRect picture = [_zoom shown:NXUnzoomed(video, playerLayer, host.layer)];
    CGRect middle = CGRectInset(host.bounds, host.bounds.size.width * kTapEdge, host.bounds.size.height * kTapEdge);
    CGPoint p = [touch locationInView:host];
    return CGRectContainsPoint(middle, p) && CGRectContainsPoint(picture, p);
}

// Netflix draws its timeline in SwiftUI (no UIControl to stop at), so it is found by
// the text it exposes. Looked up when a finger lands low on the screen.
- (BOOL)onNetflixTimeline:(UITouch*)touch {
    if (touch.timestamp == _timelineTouch) {
        return _onTimeline;  // the same touch, asked for the other gesture
    }
    _timelineTouch = touch.timestamp;
    _onTimeline = NO;
    UIWindow* window = _host.window;
    CGPoint p = [touch locationInView:window];
    CGSize screen = window.bounds.size;
    if (!window || p.y < screen.height * NXZ_TIMELINE_LOWEST - NXZ_TIMELINE_REACH) {
        return NO;
    }
    for (NXItem* item in [self screenItems]) {
        if (item.view.window == window && [item.text hasPrefix:@"Remaining Time"] &&
            nxz_on_timeline(p.y, CGRectGetMidY(item.frame), screen.height)) {
            _onTimeline = YES;
            NXLog(@"timeline: touch at %.0f, %.0f is on its row (\"%@\" at %@, screen %.0fx%.0f)", p.x, p.y, item.text,
                  NSStringFromCGRect(item.frame), screen.width, screen.height);
            break;
        }
    }
    return _onTimeline;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer*)other {
    if ((gesture == _pinch && other == _drag) || (gesture == _drag && other == _pinch)) {
        return YES;
    }
    return ![_gestures containsObject:other];  // alongside Netflix's, but one of ours at a time
}

- (AVPlayer*)player {
    return _playerLayer.player;
}

- (double)duration {
    AVPlayerItem* item = self.player.currentItem;
    double d = item ? CMTimeGetSeconds(item.duration) : NAN;
    if (isfinite(d) && d > 0) {
        return d;
    }
    NSValue* range = item.seekableTimeRanges.lastObject;
    if (range) {
        double end = CMTimeGetSeconds(CMTimeRangeGetEnd(range.CMTimeRangeValue));
        if (isfinite(end)) {
            return end;
        }
    }
    return 0;
}

- (void)seekTo:(double)seconds exact:(BOOL)exact {
    CMTime time = CMTimeMakeWithSeconds(MAX(0, seconds), 600);
    CMTime tolerance = exact ? kCMTimeZero : CMTimeMakeWithSeconds(1, 600);
    [self.player seekToTime:time toleranceBefore:tolerance toleranceAfter:tolerance completionHandler:^(BOOL done){
    }];
}

- (void)panned:(UIPanGestureRecognizer*)pan {
    UIView* host = _host;
    if (!host) {
        return;
    }
    CGSize size = host.bounds.size;
    CGPoint move = [pan translationInView:host];
    switch (pan.state) {
        case UIGestureRecognizerStateBegan: {
            CGPoint v = [pan velocityInView:host];
            // Brightness and volume go by where the finger first touched
            // (NXGestureZones.h); vertical swipes in the middle do nothing.
            NXZone zone = nxz_vertical(_touchX, pan.view.bounds.size.width);
            if (fabs(v.x) > fabs(v.y) * 1.2) {
                _pan = [self duration] > 0 ? NXPanSeek : NXPanNone;
                _panStart = CMTimeGetSeconds(self.player.currentTime);
                _panTarget = _panStart;
            } else if (fabs(v.y) > fabs(v.x) && zone == NXZoneVolume) {
                _pan = NXPanVolume;
                _panStart = AVAudioSession.sharedInstance.outputVolume;
                [self borrowVolumeViewFor:kVolumeViewAfter];
            } else if (fabs(v.y) > fabs(v.x) && zone == NXZoneBrightness) {
                _pan = NXPanBrightness;
                _panStart = UIScreen.mainScreen.brightness;
            } else {
                _pan = NXPanNone;
            }
            _panBucket = LONG_MIN;
            break;
        }
        case UIGestureRecognizerStateChanged:
            [self panMoved:move size:size];
            break;
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
            if (_pan == NXPanSeek) {
                [self seekTo:_panTarget exact:YES];
            }
            if (_pan != NXPanNone) {
                [_hud hideSoon];
            }
            if (_pan == NXPanVolume) {
                [self borrowVolumeViewFor:kVolumeViewAfter];
            }
            _pan = NXPanNone;
            break;
        default:
            break;
    }
}

// A haptic tick whenever `value` enters a new step of `step`, and a bump at the ends.
- (void)hapticFor:(double)value step:(double)step min:(double)min max:(double)max {
    long bucket = (long)floor(value / step);
    if (value <= min || value >= max) {
        bucket = value <= min ? LONG_MIN + 1 : LONG_MAX;
    }
    if (_panBucket == LONG_MIN) {
        _panBucket = bucket;  // first move: no feedback for where it started
        return;
    }
    if (bucket != _panBucket) {
        if (bucket == LONG_MIN + 1 || bucket == LONG_MAX) {
            [NXHaptics bump];
        } else {
            [NXHaptics tick];
        }
        _panBucket = bucket;
    }
}

- (void)panMoved:(CGPoint)move size:(CGSize)size {
    switch (_pan) {
        case NXPanSeek: {
            double duration = [self duration];
            double span = MIN(MAX(duration, 1), kSeekSpanMax);
            _panTarget = MAX(0, MIN(duration, _panStart + move.x / size.width * span));
            double offset = _panTarget - _panStart;
            [self hapticFor:_panTarget step:duration < 120 ? 2 : 10 min:0 max:duration];
            [_hud showTitle:[NSString stringWithFormat:@"%@ %@", NXTime(fabs(offset)), offset < 0 ? @"←" : @"→"]
                      image:nil
                   fraction:duration > 0 ? _panTarget / duration : -1
                       left:NXTime(_panTarget)
                      right:NXTime(duration)
                       hold:YES];
            CFTimeInterval now = CACurrentMediaTime();
            if (now - _lastPreview > kPreviewInterval) {
                _lastPreview = now;
                [self seekTo:_panTarget exact:NO];
            }
            break;
        }
        case NXPanVolume: {
            float volume = (float)MAX(0, MIN(1, _panStart - move.y / size.height * 1.2));
            [self hapticFor:volume step:0.01 min:0 max:1];
            [self setSystemVolume:volume];
            [_hud showTitle:[NSString stringWithFormat:@"%.0f%%", volume * 100]
                      image:volume <= 0 ? @"speaker.slash.fill" : @"speaker.wave.2.fill"
                   fraction:volume
                       left:nil
                      right:nil
                       hold:YES];
            break;
        }
        case NXPanBrightness: {
            double brightness = MAX(0, MIN(1, _panStart - move.y / size.height * 1.2));
            [self hapticFor:brightness step:0.01 min:0 max:1];
            UIScreen.mainScreen.brightness = brightness;
            [_hud showTitle:[NSString stringWithFormat:@"%.0f%%", brightness * 100]
                      image:@"sun.max.fill"
                   fraction:brightness
                       left:nil
                      right:nil
                       hold:YES];
            break;
        }
        case NXPanNone:
            break;
    }
}

// While a volume view is in the window iOS shows no volume pill. Ours is there only
// around a volume swipe, so the side buttons get the pill and a swipe shows just our
// HUD. Each call restarts the wait; it never leaves in the middle of a swipe.
- (void)borrowVolumeViewFor:(NSTimeInterval)seconds {
    UIWindow* window = _host.window;
    if (!_volumeView || !window) {
        return;
    }
    if (_volumeView.superview != window) {
        [window addSubview:_volumeView];
    }
    NSUInteger borrow = ++_volumeBorrows;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (borrow == self->_volumeBorrows && self->_pan != NXPanVolume) {
            [self->_volumeView removeFromSuperview];
        }
    });
}

// Netflix keeps invisible volume views of its own in places (its PlayerControls make
// one at alpha 0.01), with the same effect on the pill. Any found while the player
// shows is hidden, and given back when the player closes.
- (void)releaseNetflixVolumeViews {
    for (UIWindow* window in [self windows]) {
        NSMutableArray<UIView*>* stack = [NSMutableArray arrayWithObject:window];
        NSUInteger visited = 0;
        while (stack.count && visited++ < 6000) {
            UIView* v = stack.lastObject;
            [stack removeLastObject];
            if (![v isKindOfClass:MPVolumeView.class]) {
                [stack addObjectsFromArray:v.subviews];
            } else if (v != _volumeView && !v.hidden && v.alpha < 0.05) {
                v.hidden = YES;
                [_netflixVolumeViews addObject:v];
                NXLog(@"volume: hid Netflix's invisible volume view (%@ in %@)", NSStringFromClass(v.class),
                      NSStringFromClass(v.superview.class));
            }
        }
    }
}

- (void)setSystemVolume:(float)volume {
    for (UIView* v in _volumeView.subviews) {
        if ([v isKindOfClass:UISlider.class]) {
            UISlider* slider = (UISlider*)v;
            slider.value = volume;
            [slider sendActionsForControlEvents:UIControlEventValueChanged];
            return;
        }
    }
}

- (void)pinched:(UIPinchGestureRecognizer*)pinch {
    CGPoint finger = [pinch locationInView:pinch.view];  // the window
    switch (pinch.state) {
        case UIGestureRecognizerStateBegan:
            if (![_zoom beginPinch:finger]) {
                pinch.enabled = NO;  // no picture to zoom yet
                pinch.enabled = YES;
                return;
            }
            _drag.enabled = NO;  // the pinch moves the picture too
            _drag.enabled = YES;
            _zoomReach = _zoom.reach;
            break;
        case UIGestureRecognizerStateChanged:
            if (!_zoom.pinching || pinch.numberOfTouches < 2) {
                return;  // (with one finger up, the middle would jump to the other)
            }
            [_zoom pinch:pinch.scale at:finger];
            if (_zoom.reach != _zoomReach) {
                _zoomReach = _zoom.reach;
                if (_zoomReach >= 0) {
                    [NXHaptics tick];
                }
            }
            [_hud showTitle:_zoom.title image:_zoom.symbol fraction:-1 left:nil right:nil hold:YES];
            break;
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
            if (!_zoom.pinching) {
                return;
            }
            [_zoom endPinch];
            if (_zoom.reach >= 0) {
                [NXHaptics bump];
            }
            [_hud showTitle:_zoom.title image:_zoom.symbol fraction:-1 left:nil right:nil hold:YES];
            [_hud hideSoon];
            break;
        default:
            break;
    }
}

- (void)dragged:(UIPanGestureRecognizer*)drag {
    switch (drag.state) {
        case UIGestureRecognizerStateBegan:
            [_zoom beginDrag];
            break;
        case UIGestureRecognizerStateChanged:
            if (drag.numberOfTouches == 2) {
                [_zoom drag:[drag translationInView:drag.view]];
            }
            break;
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
            [_zoom endDrag];
            break;
        default:
            break;
    }
}

- (void)held:(UILongPressGestureRecognizer*)hold {
    AVPlayer* player = self.player;
    if (hold.state == UIGestureRecognizerStateBegan) {
        _rateBeforeHold = player.rate;
        player.rate = 2.0;
        [NXHaptics thud];
        [_hud showTitle:@"2×" image:@"forward.fill" fraction:-1 left:nil right:nil hold:YES];
    } else if (hold.state == UIGestureRecognizerStateEnded || hold.state == UIGestureRecognizerStateCancelled ||
               hold.state == UIGestureRecognizerStateFailed) {
        player.rate = _rateBeforeHold > 0 ? _rateBeforeHold : 0;
        [NXHaptics bump];
        [_hud hideSoon];
    }
}

- (void)twoFingerTapped:(UITapGestureRecognizer*)tap {
    AVPlayer* player = self.player;
    [NXHaptics bump];
    BOOL playing = player.rate > 0;
    if (playing) {
        [player pause];
    } else {
        [player play];
    }
    if (_tapLogs++ < 20 && tap.numberOfTouches >= 2) {
        CGPoint a = [tap locationOfTouch:0 inView:_host], b = [tap locationOfTouch:1 inView:_host];
        NXLog(@"tap: two fingers at %.0f, %.0f and %.0f, %.0f: %@", a.x, a.y, b.x, b.y, playing ? @"pause" : @"play");
    }
}

- (void)showDelayHUD:(BOOL)hold {
    [_hud showTitle:[NSString stringWithFormat:@"%+.2f s", _delay]
              image:@"captions.bubble.fill"
           fraction:-1
               left:_delay > 0 ? @"Subtitles later" : (_delay < 0 ? @"Subtitles earlier" : @"As in the file")
              right:nil
               hold:hold];
}

- (UIViewController*)topController {
    UIViewController* top = _host.window.rootViewController ?: [self windows].firstObject.rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

#pragma mark - Our button in Netflix's top bar, and the Fansub menu

static BOOL NXIsTopBarLabel(NSString* label) {
    if (!label.length) {
        return NO;
    }
    return [label hasPrefix:@"Cast"] || [label rangeOfString:@"Lock" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [label rangeOfString:@"Picture in Picture" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

// A view's frame in its superview as laid out, ignoring the transform we give it.
static CGRect NXLaidOutFrame(UIView* v) {
    CGSize size = v.bounds.size;
    CGPoint anchor = v.layer.anchorPoint;
    return CGRectMake(v.center.x - size.width * anchor.x, v.center.y - size.height * anchor.y, size.width, size.height);
}

// How visible a view is (its own fade and its ancestors'), up to `stop`.
static CGFloat NXOpacity(UIView* view, UIView* stop) {
    CGFloat opacity = 1;
    for (UIView* v = view; v && v != stop; v = v.superview) {
        if (v.hidden) {
            return 0;
        }
        CALayer* shown = v.layer.presentationLayer ?: v.layer;
        opacity *= shown.opacity;
    }
    return opacity;
}

// Netflix's top-right buttons (cast, picture in picture, lock), found by their
// accessibility labels; the rightmost labelled one.
- (UIView*)findTopBarAnchorIn:(UIWindow*)window {
    CGSize size = window.bounds.size;
    UIView* best = nil;
    CGFloat bestX = -1;
    NSMutableArray<UIView*>* stack = [NSMutableArray arrayWithObject:window];
    NSUInteger visited = 0;
    while (stack.count && visited < 6000) {
        UIView* v = stack.lastObject;
        [stack removeLastObject];
        visited++;
        if (v.hidden || v == _menuButton || v == _hud) {
            continue;
        }
        // The page left under the player has its own Cast button in its navigation
        // bar; anchoring there puts our button where it cannot be seen.
        if ([v isKindOfClass:UINavigationBar.class] || [NSStringFromClass(v.class) isEqualToString:@"_UITAMICAdaptorView"]) {
            continue;
        }
        if (NXIsTopBarLabel(v.accessibilityLabel)) {
            CGRect f = [v convertRect:v.bounds toView:window];
            if (CGRectGetMidY(f) < size.height * 0.3 && CGRectGetMidX(f) > size.width * 0.5 && f.size.width < 120 &&
                CGRectGetMidX(f) > bestX) {
                best = v;
                bestX = CGRectGetMidX(f);
            }
        }
        [stack addObjectsFromArray:v.subviews];
    }
    return best;
}

// The buttons in a row with `anchor` (siblings at the same height, on the right half
// of the screen), left to right. Goes up a level while the anchor is alone in its
// superview (a button wrapped in its own container).
- (NSArray<UIView*>*)topBarRowWith:(UIView*)anchor container:(UIView* __autoreleasing*)container {
    UIWindow* window = anchor.window;
    UIView* a = anchor;
    for (int level = 0; level < 3 && a.superview; level++) {
        UIView* parent = a.superview;
        CGRect af = NXLaidOutFrame(a);
        NSMutableArray<UIView*>* row = [NSMutableArray array];
        for (UIView* s in parent.subviews) {
            if (s == _menuButton || s.hidden) {
                continue;
            }
            CGRect sf = NXLaidOutFrame(s);
            CGFloat midX = [parent convertPoint:CGPointMake(CGRectGetMidX(sf), 0) toView:window].x;
            if (fabs(CGRectGetMidY(sf) - CGRectGetMidY(af)) < 12 && sf.size.width < 140 &&
                sf.size.height < af.size.height * 1.6 + 8 && midX > window.bounds.size.width * 0.5) {
                [row addObject:s];
            }
        }
        if (row.count >= 2) {
            [row sortUsingComparator:^NSComparisonResult(UIView* x, UIView* y) {
                return CGRectGetMinX(NXLaidOutFrame(x)) < CGRectGetMinX(NXLaidOutFrame(y)) ? NSOrderedAscending : NSOrderedDescending;
            }];
            *container = parent;
            return row;
        }
        a = parent;
    }
    *container = anchor.superview;
    return @[ anchor ];
}

- (UIButton*)makeMenuButtonLike:(UIView*)netflixButton {
    CGFloat icon = 24;
    NSMutableArray<UIView*>* stack = [NSMutableArray arrayWithObject:netflixButton];
    while (stack.count) {  // size the icon like Netflix's own
        UIView* v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:UIImageView.class] && v.bounds.size.height >= 12) {
            icon = MIN(v.bounds.size.height, 30);
            break;
        }
        [stack addObjectsFromArray:v.subviews];
    }
    UIImageSymbolConfiguration* config = [UIImageSymbolConfiguration configurationWithPointSize:round(icon * 0.82)
                                                                                         weight:UIImageSymbolWeightRegular];
    UIImage* image = [UIImage systemImageNamed:@"switch.2" withConfiguration:config]
                         ?: [UIImage systemImageNamed:@"slider.horizontal.3" withConfiguration:config];
    UIButton* button = [UIButton buttonWithType:UIButtonTypeCustom];
    [button setImage:[image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
    button.tintColor = UIColor.whiteColor;
    button.accessibilityLabel = @"Fansub Settings";
    [button addTarget:self action:@selector(menuButtonTapped) forControlEvents:UIControlEventTouchUpInside];
    return button;
}

// Puts our button right of Netflix's last top-bar button and moves Netflix's buttons
// one slot to the left, so the row keeps its right margin. In a stack view the stack
// does the moving. Without Netflix's buttons, mirrors the close button at the right.
- (void)placeMenuButton {
    UIWindow* window = _host.window;
    if (!window) {
        return;
    }
    if (!_topAnchor.window || _topAnchor.window != window || _topAnchor.hidden) {
        _topAnchor = [self findTopBarAnchorIn:window];
    }
    UIView* anchor = _topAnchor;
    NSString* summary;
    if (anchor) {
        UIView* container = nil;
        NSArray<UIView*>* row = [self topBarRowWith:anchor container:&container];
        UIView* last = row.lastObject;
        if (!_menuButton) {
            _menuButton = [self makeMenuButtonLike:last];
        }
        if ([container isKindOfClass:UIStackView.class]) {
            UIStackView* bar = (UIStackView*)container;
            if (_menuButton.superview != bar) {
                [_menuButton removeFromSuperview];
                [bar addArrangedSubview:_menuButton];
                [_menuButton.widthAnchor constraintEqualToConstant:NXLaidOutFrame(last).size.width].active = YES;
            }
            summary = [NSString stringWithFormat:@"added to Netflix's stack of %lu buttons", (unsigned long)row.count];
        } else {
            CGRect slot = NXLaidOutFrame(last);
            CGFloat step = row.count >= 2 ? CGRectGetMinX(slot) - CGRectGetMinX(NXLaidOutFrame(row[row.count - 2]))
                                          : slot.size.width + 20;
            if (_menuButton.superview != container) {
                [_menuButton removeFromSuperview];
                [container addSubview:_menuButton];
            }
            if (!CGRectEqualToRect(_menuButton.frame, slot)) {
                _menuButton.frame = slot;
            }
            CGAffineTransform moved = CGAffineTransformMakeTranslation(-step, 0);
            for (UIView* v in row) {
                if (!CGAffineTransformEqualToTransform(v.transform, moved)) {
                    v.transform = moved;
                }
                [_shifted addObject:v];
            }
            summary = [NSString stringWithFormat:@"placed after %lu buttons, which moved %.0f pt left", (unsigned long)row.count, step];
        }
        _menuButtonMirror = last;
        _menuButtonMirrorStop = container;
        summary = [NSString stringWithFormat:@"top bar: anchor \"%@\" (%@), row %@ in %@: %@", anchor.accessibilityLabel,
                                             NSStringFromClass(anchor.class),
                                             [[row valueForKey:@"class"] componentsJoinedByString:@","],
                                             NSStringFromClass(container.class), summary];
    } else {
        // No cast / picture in picture / lock button: sit at the top right, level
        // with Netflix's close (X) button and fading with it.
        UIView* close = nil;
        NSMutableArray<UIView*>* stack = [NSMutableArray arrayWithObject:window];
        while (stack.count && !close) {
            UIView* v = stack.lastObject;
            [stack removeLastObject];
            if ([v.accessibilityLabel isEqualToString:@"Back to Browse"]) {
                close = v;
            }
            [stack addObjectsFromArray:v.subviews];
        }
        if (!close) {
            return;
        }
        if (!_menuButton) {
            _menuButton = [self makeMenuButtonLike:close];
        }
        if (_menuButton.superview != window) {
            [_menuButton removeFromSuperview];
            [window addSubview:_menuButton];
        }
        CGRect c = [close convertRect:close.bounds toView:window];
        CGFloat size = MAX(c.size.width, 44);
        CGFloat inset = CGRectGetMinX(c) - window.safeAreaInsets.left;
        _menuButton.frame = CGRectMake(window.bounds.size.width - window.safeAreaInsets.right - inset - size,
                                       CGRectGetMidY(c) - size / 2, size, size);
        _menuButtonMirror = close;
        _menuButtonMirrorStop = window;
        summary = @"top bar: Netflix's cast / lock buttons not found; button placed opposite the close button";
    }
    if (![summary isEqualToString:_topBarLog]) {
        _topBarLog = summary;
        NXLog(@"%@", summary);
    }
}

// Our button fades in and out with Netflix's controls.
- (void)mirrorMenuButton {
    UIView* mirror = _menuButtonMirror;
    if (!_menuButton.superview || !mirror) {
        return;
    }
    CGFloat opacity = NXOpacity(mirror, _menuButtonMirrorStop);
    if (fabs(_menuButton.alpha - opacity) > 0.01) {
        _menuButton.alpha = opacity;
    }
}

- (void)removeMenuButton {
    for (UIView* v in _shifted) {
        v.transform = CGAffineTransformIdentity;
    }
    [_shifted removeAllObjects];
    [_menuButton removeFromSuperview];
    _menuButton = nil;
    _topAnchor = nil;
    _topBarLog = nil;
}

- (BOOL)menuOpen {
    return _menuWindow && !_menuWindow.hidden;
}

- (void)menuButtonTapped {
    if ([self menuOpen] && !_menuClosing) {
        [self closeMenuAnimated:YES];
        return;
    }
    UIWindow* window = _menuButton.window ?: _host.window;
    UIWindowScene* scene = window.windowScene;
    if (!scene) {
        return;
    }
    [NXHaptics tick];
    if (!_menu) {
        _menu = [NXMenu new];
        _menu.actions = self;
    }
    [self refreshPanel];
    // (Read before Netflix's controls, and our button among them, are hidden.)
    CGRect button = _menuButton.window == window ? [_menuButton convertRect:_menuButton.bounds toView:window] : CGRectNull;
    [self hideNetflixControls];
    if (!_menuWindow || _menuWindow.windowScene != scene) {
        _menuWindow.hidden = YES;
        _menuWindow = [[UIWindow alloc] initWithWindowScene:scene];
        _menuWindow.windowLevel = UIWindowLevelNormal + 5;
        _menuWindow.backgroundColor = UIColor.clearColor;
        NXMenuOverlay* overlay = [NXMenuOverlay new];
        overlay.view.backgroundColor = UIColor.clearColor;
        __weak NXController* weakSelf = self;
        ((NXMenuBackground*)overlay.view).tapped = ^{
            [weakSelf closeMenuAnimated:YES];
        };
        _menuWindow.rootViewController = overlay;
    }
    _menuWindow.frame = window.frame;
    _menuWindow.hidden = NO;  // shown, never made key: Netflix keeps the keyboard and focus
    UIView* root = _menuWindow.rootViewController.view;
    [root layoutIfNeeded];

    // Top right, over our button, like a player's settings menu. Both windows cover
    // the screen, so window coordinates match.
    UIEdgeInsets safe = window.safeAreaInsets;
    CGSize bounds = window.bounds.size;
    CGFloat right = bounds.width - MAX(safe.right, 16);
    if (_menuButton.window == window) {
        right = MIN(right, CGRectGetMaxX([_menuButton convertRect:_menuButton.bounds toView:window]) + 12);
    }
    CGFloat top = MAX(safe.top, 12);
    CGFloat maxHeight = bounds.height - top - MAX(safe.bottom, 12);
    CGFloat width = MIN(372, bounds.width - 32);
    CGSize size = [_menu sizeForWidth:width maxHeight:maxHeight];
    CGPoint from = CGRectIsNull(button) ? CGPointMake(right - 34, top + 22)
                                        : CGPointMake(CGRectGetMidX(button), CGRectGetMidY(button));
    _menuSource = CGRectMake(from.x - 22, from.y - 22, 44, 44);
    _menuTurn++;
    _menuClosing = NO;
    _menuWindow.userInteractionEnabled = YES;
    // It grows out of the button: first laid out whole, then drawn into the button.
    [UIView performWithoutAnimation:^{
        [self->_menu.layer removeAllAnimations];
        self->_menu.frame = CGRectMake(right - size.width, top, size.width, size.height);
        if (self->_menu.superview != root) {
            [root addSubview:self->_menu];
        }
        [self->_menu expand];
        [self->_menu layoutIfNeeded];
        [self->_menu collapseInto:CGRectOffset(self->_menuSource, -(right - size.width), -top)];
        self->_menu.alpha = 0;
    }];
    [UIView animateWithDuration:0.12 animations:^{ self->_menu.alpha = 1; }];
    [UIView animateWithDuration:0.45
                          delay:0
         usingSpringWithDamping:0.76
          initialSpringVelocity:0.4
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{ [self->_menu expand]; }
                     completion:nil];
}

// Netflix's controls (top bar, play / seek buttons, bottom bar, brightness) step
// aside while the menu is open: the largest view above the top bar that does not
// also hold the video, so the picture and subtitles stay.
- (void)hideNetflixControls {
    UIView* host = _host;
    UIView* controls = nil;
    for (UIView* v = _menuButton.superview ?: _topAnchor; v && v != host.window; v = v.superview) {
        if (!host || [host isDescendantOfView:v]) {
            break;
        }
        controls = v;
    }
    if (!controls || controls.hidden) {
        return;
    }
    controls.hidden = YES;
    _hiddenControls = controls;
    static NSString* logged;
    NSString* line = [NSString stringWithFormat:@"menu open: Netflix's controls hidden (%@, %.0fx%.0f)",
                                                NSStringFromClass(controls.class), controls.bounds.size.width,
                                                controls.bounds.size.height];
    if (![line isEqualToString:logged]) {
        logged = line;
        NXLog(@"%@", line);
    }
}

- (void)showNetflixControls {
    _hiddenControls.hidden = NO;
    _hiddenControls = nil;
}

- (void)closeMenu {
    [self closeMenuAnimated:NO];
}

// Not animated before a picker or share sheet opens, so nothing covers it.
- (void)closeMenuAnimated:(BOOL)animated {
    UIWindow* menuWindow = _menuWindow;
    NXMenu* menu = _menu;
    if (!menuWindow || menuWindow.hidden) {
        return;
    }
    if (animated && _menuClosing) {
        return;
    }
    [self showNetflixControls];
    NSUInteger turn = ++_menuTurn;
    if (!animated) {
        _menuClosing = NO;
        [menu.layer removeAllAnimations];
        menu.alpha = 0;
        menuWindow.hidden = YES;
        return;
    }
    // Back into the button, gone as it gets there. Netflix has its touches at once.
    _menuClosing = YES;
    menuWindow.userInteractionEnabled = NO;
    CGRect source = CGRectOffset(_menuSource, -menu.frame.origin.x, -menu.frame.origin.y);
    [UIView animateWithDuration:0.12 delay:0.2 options:0 animations:^{ menu.alpha = 0; } completion:nil];
    [UIView animateWithDuration:0.32
        delay:0
        usingSpringWithDamping:1
        initialSpringVelocity:0
        options:UIViewAnimationOptionBeginFromCurrentState
        animations:^{ [menu collapseInto:source]; }
        completion:^(BOOL finished) {
            if (turn == self->_menuTurn) {  // not reopened meanwhile
                self->_menuClosing = NO;
                menuWindow.hidden = YES;
            }
        }];
}

#pragma mark - Timing match against Netflix's own subtitles

// Turns on Netflix's own subtitles (English if it has them) without drawing them,
// collects when each line starts while the episode plays, and lines those times up
// with the fansub's spoken lines (NXMatchTimings). A confident result becomes the
// delay (and speed, for a drifting release).
- (void)startMatch {
    AVPlayerItem* item = self.player.currentItem;
    if (!item || !_subtitles.loaded) {
        [NXHaptics failure];
        [_hud showTitle:@"Nothing to match" image:@"waveform" fraction:-1 left:@"Play an episode with a file loaded" right:nil hold:NO];
        return;
    }
    AVAsset* asset = item.asset;
    AVMediaSelectionGroup* group =
        [asset statusOfValueForKey:@"availableMediaCharacteristicsWithMediaSelectionOptions" error:nil] == AVKeyValueStatusLoaded
            ? [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible]
            : nil;
    NSArray* full = [AVMediaSelectionGroup mediaSelectionOptionsFromArray:group.options ?: @[]
                                                withoutMediaCharacteristics:@[ AVMediaCharacteristicContainsOnlyForcedSubtitles ]];
    AVMediaSelectionOption* option =
        [AVMediaSelectionGroup mediaSelectionOptionsFromArray:full filteredAndSortedAccordingToPreferredLanguages:@[ @"en" ]].firstObject
            ?: full.firstObject;
    if (!option) {
        [NXHaptics failure];
        [_hud showTitle:@"No Netflix subtitles" image:@"waveform" fraction:-1 left:@"to match against" right:nil hold:NO];
        NXLog(@"timing match: this episode has no Netflix subtitles");
        return;
    }
    _matchItem = item;
    _matchBefore = [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:group];
    _matchCues = [NSMutableArray array];
    _matchCueStart = NAN;
    _matchLanguage = option.displayName;
    _matchOutput = [[AVPlayerItemLegibleOutput alloc] initWithMediaSubtypesForNativeRepresentation:@[]];
    _matchOutput.suppressesPlayerRendering = YES;  // heard, not drawn
    [_matchOutput setDelegate:self queue:dispatch_get_main_queue()];
    [item addOutput:_matchOutput];
    [item selectMediaOption:option inMediaSelectionGroup:group];
    _matchTimer = [NSTimer scheduledTimerWithTimeInterval:kMatchLimit
                                                   target:self
                                                 selector:@selector(matchTimedOut)
                                                 userInfo:nil
                                                  repeats:NO];
    if (self.player.rate == 0) {
        [self.player play];
    }
    NXLog(@"timing match: listening to Netflix's %@ subtitles", _matchLanguage);
    [NXHaptics tick];
    [_hud showTitle:@"Matching timing" image:@"waveform" fraction:-1 left:@"Keep watching…" right:nil hold:YES];
    [self refreshPanel];
}

- (void)legibleOutput:(AVPlayerItemLegibleOutput*)output
    didOutputAttributedStrings:(NSArray<NSAttributedString*>*)strings
           nativeSampleBuffers:(NSArray*)nativeSamples
                   forItemTime:(CMTime)itemTime {
    if (output != _matchOutput) {
        return;
    }
    double t = CMTimeGetSeconds(itemTime);
    if (!isfinite(t)) {
        return;
    }
    NSString* text = [[strings valueForKey:@"string"] componentsJoinedByString:@" "];
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!isnan(_matchCueStart)) {  // the line showing until now ends here
        [_matchCues addObject:[NSValue valueWithCGPoint:CGPointMake(_matchCueStart, t)]];
        _matchCueStart = NAN;
        [self matchProgress];
    }
    if (text.length) {
        _matchCueStart = t;
    }
}

- (void)matchProgress {
    NSUInteger count = _matchCues.count;
    [_hud showTitle:@"Matching timing"
              image:@"waveform"
           fraction:MIN(1, count / 20.0)
               left:[NSString stringWithFormat:@"%lu lines heard", (unsigned long)count]
              right:_matchLanguage
               hold:YES];
    [self refreshPanel];
    if (count < 12) {
        return;
    }
    double frame = [self frameDuration];
    double phase = isnan(_gridPhase) ? [self gridPhaseFromCues:_matchCues frame:frame] : _gridPhase;
    NXSyncResult* result = NXMatchTimings(_matchCues, [_subtitles dialogueTimes], frame, isnan(phase) ? 0 : phase);
    double span = _matchCues.lastObject.CGPointValue.x - _matchCues.firstObject.CGPointValue.x;
    // Done once the frame vote is clear (or, without one, after more lines).
    if (result.confident && ((result.snapped && count >= 20) || count >= 45 || span >= 240)) {
        [self finishMatch:nil];
    }
}

- (void)matchTimedOut {
    [self finishMatch:@"time limit"];
}

// reason nil: finished normally. Applies the result only when confident.
- (void)finishMatch:(NSString*)reason {
    AVPlayerItemLegibleOutput* output = _matchOutput;
    if (!output) {
        return;
    }
    _matchOutput = nil;
    [_matchTimer invalidate];
    _matchTimer = nil;
    AVPlayerItem* item = _matchItem;
    if (item) {
        [item removeOutput:output];
        AVMediaSelectionGroup* group = [item.asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
        if (group) {
            [item selectMediaOption:[self trackOn] ? nil : _matchBefore inMediaSelectionGroup:group];
        }
    }
    double frame = [self frameDuration];
    double phase = isnan(_gridPhase) ? [self gridPhaseFromCues:_matchCues frame:frame] : _gridPhase;
    NXSyncResult* result = NXMatchTimings(_matchCues, [_subtitles dialogueTimes], frame, isnan(phase) ? 0 : phase);
    _lastMatch = result;
    NXLog(@"timing match: frame %.3f ms, grid phase %@", frame * 1000,
          isnan(phase) ? @"unknown (0 used)"
                       : [NSString stringWithFormat:@"%.1f ms (%@)", phase * 1000, isnan(_gridPhase) ? @"from the cues" : _gridSource]);
    // Every cue, for checking the match offline: start-end in ms.
    NSMutableArray* cueText = [NSMutableArray array];
    for (NSValue* cue in _matchCues) {
        [cueText addObject:[NSString stringWithFormat:@"%.0f-%.0f", cue.CGPointValue.x * 1000, cue.CGPointValue.y * 1000]];
        if (cueText.count == 40) {
            NXLog(@"timing match cues: %@", [cueText componentsJoinedByString:@" "]);
            [cueText removeAllObjects];
        }
    }
    if (cueText.count) {
        NXLog(@"timing match cues: %@", [cueText componentsJoinedByString:@" "]);
    }
    double duration = [self duration];
    NXLog(@"timing match (%@, %@ subtitles): %@; Netflix episode %@, fansub's last line %@", reason ?: @"done",
          _matchLanguage, [result summary], NXTime(duration), NXTime(_subtitles.lastLineEnd));
    if (_matchCues.count) {
        NSMutableArray* firsts = [NSMutableArray array];
        for (NSValue* cue in [_matchCues subarrayWithRange:NSMakeRange(0, MIN(_matchCues.count, 5))]) {
            [firsts addObject:NXTime(cue.CGPointValue.x)];
        }
        NXLog(@"timing match: first Netflix lines at %@", [firsts componentsJoinedByString:@", "]);
    }
    if (result.confident) {
        _delay = result.delay;
        _rate = result.rate;
        [self saveDelay];
        [NXHaptics success];
        [_hud showTitle:@"Timing matched"
                  image:@"checkmark.circle.fill"
               fraction:-1
                   left:[NSString stringWithFormat:@"delay %+.3f s%@%@", _delay,
                                                   result.snapped ? [NSString stringWithFormat:@" (%ld fr)", result.frames] : @"",
                                                   fabs(_rate - 1) > 1e-6 ? [NSString stringWithFormat:@" · speed %+.0f ppm", (_rate - 1) * 1e6] : @""]
                  right:[NSString stringWithFormat:@"%lu/%lu lines", (unsigned long)result.matched, (unsigned long)result.cues]
                   hold:NO];
    } else {
        [NXHaptics failure];
        [_hud showTitle:@"Couldn't match timing"
                  image:@"exclamationmark.triangle.fill"
               fraction:-1
                   left:[NSString stringWithFormat:@"%lu of %lu lines lined up", (unsigned long)result.matched, (unsigned long)result.cues]
                  right:nil
                   hold:NO];
    }
    _matchCues = nil;
    [self refreshPanel];
}

// Netflix's cues are usually timed on its frames: if most cue starts share one spot
// within the frame, that is the grid's phase. NAN when they don't agree.
- (double)gridPhaseFromCues:(NSArray<NSValue*>*)cues frame:(double)frame {
    NSUInteger bins = (NSUInteger)ceil(frame * 1000);
    if (cues.count < 8 || bins < 8 || bins > 100) {
        return NAN;
    }
    NSUInteger counts[100] = { 0 };
    for (NSValue* cue in cues) {
        double phase = fmod(cue.CGPointValue.x, frame);
        counts[(NSUInteger)floor(phase * 1000) % bins]++;
    }
    NSUInteger best = 0, bestCount = 0;
    for (NSUInteger b = 0; b < bins; b++) {  // a 3 ms window, wrapping around
        NSUInteger c = counts[(b + bins - 1) % bins] + counts[b] + counts[(b + 1) % bins];
        if (c > bestCount) {
            bestCount = c;
            best = b;
        }
    }
    if (bestCount * 10 < cues.count * 4) {
        return NAN;  // finishMatch then logs the phase as unknown
    }
    return (best + 0.5) / 1000.0;
}

#pragma mark - Stats

static NSString* NXMbps(double bits) {
    return bits > 0 ? [NSString stringWithFormat:@"%.1f Mbps", bits / 1e6] : @"–";
}

- (NSString*)statsText {
    AVPlayer* player = self.player;
    AVPlayerItem* item = player.currentItem;
    NSMutableArray<NSString*>* lines = [NSMutableArray array];
    // Laid out like mpv's statistics page. Every value is what AVFoundation reports;
    // Netflix's video is protected, so its decoded frames cannot be inspected. "–"
    // means AVFoundation gave nothing.
    NSArray<AVPlayerItemAccessLogEvent*>* events = item.accessLog.events;
    AVPlayerItemAccessLogEvent* access = events.lastObject;
    double bytes = 0, downloaded = 0;
    long dropped = 0, stalls = 0;
    for (AVPlayerItemAccessLogEvent* e in events) {
        if (e.numberOfBytesTransferred > 0 && e.segmentsDownloadedDuration > 0) {
            bytes += e.numberOfBytesTransferred;
            downloaded += e.segmentsDownloadedDuration;
        }
        dropped += MAX(e.numberOfDroppedVideoFrames, 0);
        stalls += MAX(e.numberOfStalls, 0);
    }
    NSString* videoCodec = @"–";
    NSString* trackSize = @"–";
    NSString* audioFormat = @"–";
    float nominalFPS = 0, currentFPS = 0;
    for (AVPlayerItemTrack* track in item.tracks) {
        AVAssetTrack* source = track.assetTrack;
        id first = source.formatDescriptions.firstObject;
        if (!track.enabled || !source) {
            continue;
        }
        if ([source.mediaType isEqualToString:AVMediaTypeVideo]) {
            nominalFPS = source.nominalFrameRate;
            currentFPS = track.currentVideoFrameRate;
            if (first) {
                CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)first;
                CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(format);
                videoCodec = NXFourCC(CMFormatDescriptionGetMediaSubType(format));
                trackSize = [NSString stringWithFormat:@"%dx%d", d.width, d.height];
            }
        } else if ([source.mediaType isEqualToString:AVMediaTypeAudio] && first) {
            const AudioStreamBasicDescription* a =
                CMAudioFormatDescriptionGetStreamBasicDescription((__bridge CMAudioFormatDescriptionRef)first);
            if (a) {
                audioFormat = [NSString stringWithFormat:@"%@  %u ch  %.0f Hz", NXFourCC(a->mFormatID),
                                                         (unsigned)a->mChannelsPerFrame, a->mSampleRate];
            }
        }
    }
    CGSize size = item.presentationSize;
    AVPlayerLayer* layer = _playerLayer;
    CGFloat scale = _host.window.screen.scale;
    CGSize drawn = layer.videoRect.size;
    CGSize cap = item.preferredMaximumResolution;
    [lines addObject:[NSString stringWithFormat:@"Video     %@  %@ fps (now %@)", videoCodec,
                                                nominalFPS > 0 ? [NSString stringWithFormat:@"%.3f", nominalFPS] : @"–",
                                                currentFPS > 0 ? [NSString stringWithFormat:@"%.1f", currentFPS] : @"–"]];
    [lines addObject:[NSString stringWithFormat:@"Size      player %.0fx%.0f  track %@", size.width, size.height, trackSize]];
    double zoom = _zoom.factor;
    [lines addObject:[NSString stringWithFormat:@"On screen %.0fx%.0f px%@", drawn.width * scale * zoom,
                                                drawn.height * scale * zoom,
                                                _zoom.zoomed ? [NSString stringWithFormat:@"  zoom x%.2f", zoom] : @""]];
    [lines addObject:[NSString stringWithFormat:@"Cap       %@  %@",
                                                cap.width > 0 ? [NSString stringWithFormat:@"%.0fx%.0f", cap.width, cap.height] : @"no size cap",
                                                item.preferredPeakBitRate > 0 ? NXMbps(item.preferredPeakBitRate) : @"no bitrate cap"]];
    [lines addObject:[NSString stringWithFormat:@"Bitrate   video %@  declared %@", NXMbps(access.averageVideoBitrate),
                                                NXMbps(access.indicatedBitrate)]];
    [lines addObject:[NSString stringWithFormat:@"Fetched   %@ average (%.0f MB / %.0f s)",
                                                NXMbps(downloaded > 0 ? bytes * 8 / downloaded : 0), bytes / 1e6, downloaded]];
    [lines addObject:[NSString stringWithFormat:@"Network   %@ download speed", NXMbps(access.observedBitrate)]];
    [lines addObject:[NSString stringWithFormat:@"Audio     %@", audioFormat]];
    [lines addObject:[NSString stringWithFormat:@"Frames    %ld dropped  %ld stalls", dropped, stalls]];
    double now = CMTimeGetSeconds(player.currentTime);
    double ahead = 0;
    for (NSValue* range in item.loadedTimeRanges) {
        CMTimeRange r = range.CMTimeRangeValue;
        double start = CMTimeGetSeconds(r.start), end = start + CMTimeGetSeconds(r.duration);
        if (now >= start - 0.5 && now <= end) {
            ahead = end - now;
        }
    }
    [lines addObject:[NSString stringWithFormat:@"Time      %@ / %@  ×%.2f  buffer %.0f s", NXTime(now), NXTime([self duration]),
                                                player.rate, ahead]];
    AVAsset* asset = item.asset;
    BOOL loaded = [asset statusOfValueForKey:@"availableMediaCharacteristicsWithMediaSelectionOptions" error:nil] == AVKeyValueStatusLoaded;
    AVMediaSelectionGroup* audible = loaded ? [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicAudible] : nil;
    AVMediaSelectionGroup* legible = loaded ? [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible] : nil;
    AVMediaSelectionOption* audio = audible ? [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:audible] : nil;
    AVMediaSelectionOption* subs = legible ? [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:legible] : nil;
    [lines addObject:[NSString stringWithFormat:@"Netflix   audio %@  subtitles %@", audio.displayName ?: @"–",
                                                subs.displayName ?: @"off"]];
    if (_subtitles.loaded) {
        CGSize res = _subtitles.playRes;
        [lines addObject:[NSString stringWithFormat:@"Fansub    %@", _subtitleName.stringByDeletingPathExtension]];
        [lines addObject:[NSString stringWithFormat:@"          %d lines  PlayRes %.0fx%.0f  %@", _subtitles.lineCount,
                                                    res.width, res.height, [self trackOn] ? @"on" : @"off"]];
        [lines addObject:[NSString stringWithFormat:@"Timing    delay %+.2f s  speed %+.0f ppm  render %.1f ms", _delay,
                                                    (_rate - 1) * 1e6, _subtitles.renderMs]];
        [lines addObject:[NSString stringWithFormat:@"Length    Netflix %@  fansub last line %@", NXTime([self duration]),
                                                    NXTime(_subtitles.lastLineEnd)]];
    } else {
        [lines addObject:@"Fansub    none loaded"];
    }
    [lines addObject:[NSString stringWithFormat:@"Match     %@",
                                                _matchOutput ? [NSString stringWithFormat:@"listening, %lu lines", (unsigned long)_matchCues.count]
                                                             : (_lastMatch ? [_lastMatch summary] : @"not run")]];
    return [lines componentsJoinedByString:@"\n"];
}

// A small glass panel at the top right, under Netflix's top bar.
- (void)updateStats {
    UIWindow* window = _host.window;
    BOOL show = window && _playerLayer && [NSUserDefaults.standardUserDefaults boolForKey:kStatsKey];
    if (!show) {
        [_stats removeFromSuperview];
        return;
    }
    if (!_stats) {
        UIVisualEffect* glass = NXGlassEffect();
        _stats = [[UIVisualEffectView alloc] initWithEffect:glass];
        if (!glass) {
            _stats.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.78];
        }
        _stats.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        _stats.userInteractionEnabled = NO;
        _stats.layer.cornerRadius = 16;
        _stats.layer.cornerCurve = kCACornerCurveContinuous;
        _stats.clipsToBounds = YES;
        _statsLabel = [UILabel new];
        _statsLabel.numberOfLines = 0;
        _statsLabel.textColor = UIColor.whiteColor;
        _statsLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
        [_stats.contentView addSubview:_statsLabel];
    }
    if (_stats.superview != window) {
        [window addSubview:_stats];
    }
    _statsLabel.text = [self statsText];
    // The whole panel goes to the log when the picture changes.
    static NSString* logged;
    CGSize picture = self.player.currentItem.presentationSize;
    NSString* key = [NSString stringWithFormat:@"%p %.0fx%.0f %.0f", self.player.currentItem, picture.width, picture.height,
                                               self.player.currentItem.accessLog.events.lastObject.indicatedBitrate];
    if (![key isEqualToString:logged]) {
        logged = key;
        NXLog(@"stats: %@", [_statsLabel.text stringByReplacingOccurrencesOfString:@"\n" withString:@" / "]);
    }
    CGSize text = [_statsLabel sizeThatFits:CGSizeMake(window.bounds.size.width * 0.5, CGFLOAT_MAX)];
    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat width = text.width + 24, height = text.height + 16;
    _stats.frame = CGRectMake(window.bounds.size.width - MAX(safe.right, 16) - width, MAX(safe.top, 12) + 64, width, height);
    _statsLabel.frame = CGRectMake(12, 8, text.width, text.height);
    [window bringSubviewToFront:_stats];
}

#pragma mark - Fansub section actions

- (void)panelSelectOff {
    [self setTrackOn:NO];
    [NXHaptics tick];
}
- (void)panelSelectTrack {
    if (!_subtitles.loaded) {
        return;
    }
    [self setTrackOn:YES];
    [NXHaptics tick];
}
- (void)panelImport {
    [self showPicker:NXPickSubtitles];
}
- (void)panelChooseFolder {
    [self showPicker:NXPickFolder];
}
- (void)panelForgetFolder {
    [self forgetFolder];
}
- (void)panelNudgeDelay:(double)step {
    [self nudgeDelay:step];
}
- (void)panelShareLog {
    [self shareLog];
}
// Frame stepping while paused: Apple's frame step when the stream allows it,
// otherwise an exact seek of one frame.
- (void)panelStepFrame:(NSInteger)count {
    AVPlayer* player = self.player;
    AVPlayerItem* item = player.currentItem;
    if (!item) {
        return;
    }
    [player pause];
    if ((count > 0 && item.canStepForward) || (count < 0 && item.canStepBackward)) {
        [item stepByCount:count];
    } else {
        double fps = 24000.0 / 1001;
        for (AVPlayerItemTrack* track in item.tracks) {
            if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeVideo] && track.assetTrack.nominalFrameRate > 1) {
                fps = track.assetTrack.nominalFrameRate;
            }
        }
        CMTime target = CMTimeAdd(player.currentTime, CMTimeMakeWithSeconds(count / fps, 240000));
        [player seekToTime:target toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    }
    [NXHaptics tick];
    BOOL stepped = (count > 0 && item.canStepForward) || (count < 0 && item.canStepBackward);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        double now = CMTimeGetSeconds(self.player.currentTime);
        if (stepped && self.player.rate == 0) {
            [self learnFrameGridAt:now source:@"frame step"];
        }
        [self->_hud showTitle:[NSString stringWithFormat:@"%@.%03d", NXTime(floor(now)), (int)((now - floor(now)) * 1000)]
                        image:count > 0 ? @"forward.frame" : @"backward.frame"
                     fraction:-1
                         left:@"frame"
                        right:nil
                         hold:NO];
    });
}

// The sign (or line) starting nearest this moment in the file is made to start on
// the frame showing now: delay = player time * rate - its start. Signs are timed to
// the BD's shot changes, which can sit a few frames apart from Netflix's master.
- (void)panelAlignToFrame {
    AVPlayer* player = self.player;
    if (!player.currentItem || !_subtitles.loaded) {
        [NXHaptics failure];
        return;
    }
    [player pause];
    double now = CMTimeGetSeconds(player.currentTime);
    if (!isfinite(now)) {
        return;
    }
    double mapped = now * _rate - _delay;
    NSDictionary* event = [_subtitles eventStartingNear:mapped within:3];
    if (!event) {
        [NXHaptics failure];
        [_hud showTitle:@"Nothing starts near here" image:@"scope" fraction:-1 left:@"within 3 s of this frame" right:nil hold:NO];
        return;
    }
    double start = [event[@"start"] doubleValue];
    double before = _delay;
    // Frame-exact: the Netflix frame showing now (P) and the file's frame on which the
    // event first shows (Q, the first frame time at or after its start); the delay maps
    // P onto Q, so the event comes on with this frame and is off on the one before.
    double frame = [self frameDuration];
    double phase = isnan(_gridPhase) ? 0 : _gridPhase;
    double P = NXFrameShowingAt(now, frame, phase);
    double Q = NXFirstFrameAtOrAfter(start, frame, 0);
    _delay = P * _rate - Q;
    [self saveDelay];
    [self refreshPanel];
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kOffKey];
    [self setTrackOn:YES];
    [NXHaptics success];
    NXLog(@"aligned \"%@\" (%@ at %.3f s in the file, its frame %.4f s) to Netflix's frame %.4f s (now %.4f s, grid "
          @"phase %.1f ms%@): delay %+.4f s = %.2f frames (was %+.3f s)",
          event[@"label"], [event[@"sign"] boolValue] ? @"sign" : @"line", start, Q, P, now, phase * 1000,
          isnan(_gridPhase) ? @", assumed" : [@", from " stringByAppendingString:_gridSource], _delay, _delay / frame, before);
    [_hud showTitle:[NSString stringWithFormat:@"Aligned: %@", event[@"label"]]
              image:@"scope"
           fraction:-1
               left:[NSString stringWithFormat:@"delay %+.2f s", _delay]
              right:[NSString stringWithFormat:@"was %+.2f s", before]
               hold:NO];
}

- (void)panelMatchTiming {
    if (_matchOutput) {
        [self finishMatch:@"stopped"];
    } else {
        [self startMatch];
    }
}
- (void)panelSetFullQuality:(BOOL)on {
    [NSUserDefaults.standardUserDefaults setBool:on forKey:NXFullQualityKey];
    [NXHaptics tick];
    NXLog(@"quality: Full Quality switched %@; quit and reopen Netflix to apply", on ? @"on" : @"off");
}

- (void)panelSetStreamDiagnostics:(BOOL)on {
    [NSUserDefaults.standardUserDefaults setBool:on forKey:kStreamDiagnosticsKey];
    [NXHaptics tick];
    NXLog(@"Stream Diagnostics switched %@; quit and reopen Netflix to apply", on ? @"on" : @"off");
}

- (void)panelSetStats:(BOOL)on {
    [NSUserDefaults.standardUserDefaults setBool:on forKey:kStatsKey];
    [NXHaptics tick];
    [self updateStats];
}
- (void)panelClose {
    [self closeMenu];
}

- (void)nudgeDelay:(double)step {
    if (isnan(step)) {
        _delay = 0;
        _rate = 1;
    } else {
        _delay = MAX(-30, MIN(30, round((_delay + step) * 1000) / 1000));
    }
    [self saveDelay];
    [self refreshPanel];
    [NXHaptics tick];
    [self showDelayHUD:NO];
}

- (void)forgetFolder {
    NXLog(@"subtitle folder removed (Stop) for %@", _show);
    [_folder stopAccessingSecurityScopedResource];
    _folder = nil;
    if (_show) {
        [_openFolders removeObjectForKey:_show];
        NSMutableDictionary* folders = [[NSUserDefaults.standardUserDefaults dictionaryForKey:kShowFoldersKey] mutableCopy];
        [folders removeObjectForKey:_show];
        [NSUserDefaults.standardUserDefaults setObject:folders ?: @{} forKey:kShowFoldersKey];
    }
    [self loadForShow];
    [NXHaptics bump];
    [_hud showTitle:@"Folder removed" image:@"folder" fraction:-1 left:nil right:nil hold:NO];
}

- (void)showPicker:(NXPick)kind {
    _picking = kind;
    UIDocumentPickerViewController* picker;
    if (kind == NXPickFolder) {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ UTTypeFolder ]];
    } else {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ UTTypeItem ] asCopy:YES];
        picker.allowsMultipleSelection = YES;
    }
    picker.delegate = self;
    [[self topController] presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController*)controller didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
    if (_picking == NXPickFolder) {
        [self pickedFolder:urls.firstObject];
    } else {
        [self pickedFiles:urls];
    }
}

- (void)pickedFolder:(NSURL*)folder {
    if (!folder) {
        return;
    }
    BOOL access = [folder startAccessingSecurityScopedResource];
    NSData* bookmark = [folder bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
    if (!bookmark) {
        if (access) [folder stopAccessingSecurityScopedResource];
        [NXHaptics failure];
        [_hud showTitle:@"Folder not usable" image:@"exclamationmark.triangle.fill" fraction:-1 left:nil right:nil hold:NO];
        return;
    }
    if (_folder && _folder != _openFolders[_show ?: @""]) {
        [_folder stopAccessingSecurityScopedResource];
    }
    _folder = folder;  // keep the access for this run
    if (_show) {
        NSMutableDictionary* folders =
            [[NSUserDefaults.standardUserDefaults dictionaryForKey:kShowFoldersKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        folders[_show] = bookmark;
        [NSUserDefaults.standardUserDefaults setObject:folders forKey:kShowFoldersKey];
        _openFolders[_show] = folder;
        NXLog(@"subtitle folder for %@: %@", _show, folder.path);
    } else {
        NXLog(@"subtitle folder chosen while Netflix hasn't named the show (this session only): %@", folder.path);
    }
    [NXHaptics success];
    NSURL* match = _episode ? [self fileInFolderForEpisode:_episode] : nil;
    [_hud showTitle:@"Folder set"
              image:@"folder.fill"
           fraction:-1
               left:folder.lastPathComponent
              right:_show ? [NSString stringWithFormat:@"for %@", _show] : _episode
               hold:NO];
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kOffKey];  // choosing a folder picks its track
    if (match) {
        _subtitleName = nil;  // force a reload even if the same name is loaded
        if (_show) {
            [self loadForShow];
        } else {
            [self loadURL:match announce:YES];
        }
    } else {
        [self refreshPanel];
    }
}

- (void)pickedFiles:(NSArray<NSURL*>*)urls {
    NSSet* fontTypes = [NSSet setWithArray:@[ @"ttf", @"otf", @"ttc", @"otc" ]];
    NSSet* subTypes = [NSSet setWithArray:@[ @"ass", @"ssa", @"srt", @"vtt" ]];
    NSURL* subtitle = nil;
    NSUInteger fonts = 0;
    NSFileManager* fm = NSFileManager.defaultManager;
    for (NSURL* url in urls) {
        NSString* ext = url.pathExtension.lowercaseString;
        if ([fontTypes containsObject:ext]) {
            NSURL* dest = [[NXSubtitles fontsFolder] URLByAppendingPathComponent:url.lastPathComponent];
            [fm removeItemAtURL:dest error:nil];
            if ([fm copyItemAtURL:url toURL:dest error:nil]) {
                fonts++;
            }
        } else if ([subTypes containsObject:ext] && !subtitle) {
            subtitle = url;
        }
    }
    if (!subtitle) {
        [NXHaptics tick];
        [_hud showTitle:fonts ? [NSString stringWithFormat:@"%lu fonts added", (unsigned long)fonts] : @"No subtitle file"
                  image:@"textformat"
               fraction:-1
                   left:fonts ? @"used from the next load" : nil
                  right:nil
                   hold:NO];
        return;
    }
    // Keep a copy so the subtitles come back after Netflix restarts.
    // (Kept for the show playing: it comes back for that show, never another.)
    NSURL* store = _show ? [self storeFolderForShow:_show] : [self storeFolder];
    for (NSURL* old in [fm contentsOfDirectoryAtURL:store includingPropertiesForKeys:@[ NSURLIsDirectoryKey ] options:0 error:nil]) {
        NSNumber* directory = nil;
        [old getResourceValue:&directory forKey:NSURLIsDirectoryKey error:nil];
        if (!directory.boolValue) {
            [fm removeItemAtURL:old error:nil];
        }
    }
    NSURL* kept = [store URLByAppendingPathComponent:subtitle.lastPathComponent];
    [fm copyItemAtURL:subtitle toURL:kept error:nil];
    if (_show) {
        NSMutableDictionary* files =
            [[NSUserDefaults.standardUserDefaults dictionaryForKey:kShowFilesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        files[_show] = kept.lastPathComponent;
        [NSUserDefaults.standardUserDefaults setObject:files forKey:kShowFilesKey];
        NXLog(@"imported %@ for %@", kept.lastPathComponent, _show);
    }
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kOffKey];  // an imported file is picked
    [self loadURL:kept announce:YES];
}

- (void)shareLog {
    NSMutableArray<NSURL*>* files = [NSMutableArray arrayWithObject:NXLogURL()];
    if (sStreamDiagnostics && [NSFileManager.defaultManager fileExistsAtPath:NXTimingURL().path]) {
        [files addObject:NXTimingURL()];
    }
    UIActivityViewController* share = [[UIActivityViewController alloc] initWithActivityItems:files
                                                                         applicationActivities:nil];
    UIViewController* host = [self topController];
    share.popoverPresentationController.sourceView = host.view;
    [host presentViewController:share animated:YES completion:nil];
}

@end

static id<NXNativeRowHost> NXRowHost(void) {
    return NXController.shared;
}

// Netflix's brightness bar is removed: the swipe in the left zone does its job, and a
// pinch or a swipe could catch the bar. Netflix's controls still hold the view and
// talk to it, but it draws nothing and takes no touches (nor shows itself when the
// brightness changes). NFUISystemBrightnessViewRefresh is Netflix 26.7.0's.
static void NXRemoveBrightnessBar(void) {
    Class bar = NSClassFromString(@"NFUISystemBrightnessViewRefresh");
    BOOL untouchable = NXSwapMethod(bar, @selector(hitTest:withEvent:), "@@:{CGPoint=dd}@", ^IMP(IMP original) {
        return imp_implementationWithBlock(^UIView*(UIView* view, CGPoint point, UIEvent* event) {
            return nil;
        });
    });
    BOOL unseen = NXSwapMethod(bar, @selector(didMoveToWindow), "v@:", ^IMP(IMP original) {
        return imp_implementationWithBlock(^(UIView* view) {
            ((void (*)(id, SEL))original)(view, @selector(didMoveToWindow));
            view.maskView = [UIView new];  // an empty mask: whatever Netflix does, nothing shows
            view.accessibilityElementsHidden = YES;
        });
    });
    NXLog(@"brightness bar: %@", untouchable && unseen ? @"Netflix's removed" : @"Netflix's view is not as expected; left in place");
}

__attribute__((constructor)) static void NXInit(void) {
    @autoreleasepool {
        NXLog(@"loaded into %@ %@", NSBundle.mainBundle.bundleIdentifier,
              [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
        NXNativeRowInstall(NXRowHost);
        NXQualityLogInstall();
        sStreamDiagnostics = [NSUserDefaults.standardUserDefaults boolForKey:kStreamDiagnosticsKey];
        NXLog(@"Stream Diagnostics %@ (playlist and fragment probes, variant requests)", sStreamDiagnostics ? @"on" : @"off");
        if (sStreamDiagnostics) {
            NXTimingProbeInstall();
        }
        NXRemoveBrightnessBar();
        NXPiPInstall();
        dispatch_async(dispatch_get_main_queue(), ^{
            [NXController.shared start];
        });
    }
}
