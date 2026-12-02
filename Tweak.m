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
//        swipe up / down, right edge   volume
//        swipe up / down, left edge    brightness
//        tap and hold                  2x speed while held
//        two-finger tap                play / pause
//        two-finger swipe left / right subtitle delay
//    - with haptics for all of the above.
//  Taps, Netflix's buttons and its scrubber are left to Netflix; once one of these
//  gestures starts, Netflix's own taps wait for it, so its controls stay hidden.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>
#import <stdlib.h>
#import "NXSubtitles.h"
#import "NXHUD.h"
#import "NXLog.h"
#import "NXMenu.h"

static const NSTimeInterval kScanInterval = 0.5;
static const double kSeekSpanMax = 180;  // seconds for a swipe across the whole screen
static const NSTimeInterval kPreviewInterval = 0.15;
static const CGFloat kEdgeZone = 0.17;  // brightness / volume strips: this share of the screen width at each edge
static const CGFloat kMaxRenderScale = 2;

static NSString* const kDelaysKey = @"NXSubsDelays";          // { subtitle file name : seconds }
static NSString* const kLastDelayKey = @"NXSubsLastDelay";    // starting delay for new files
static NSString* const kCurrentKey = @"NXSubsCurrentName";    // manually loaded file, restored at launch
static NSString* const kFolderKey = @"NXSubsFolderBookmark";  // folder for per-episode auto-loading
static NSString* const kOffKey = @"NXSubsTrackOff";  // the fansub track is switched off (file kept)
static NSString* const kHintKey = @"NXSubsHintShown4";

static void NXInstallRealTrackHooks(void);
static void NXSynchronizeRealTrack(BOOL fansubOn);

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

@interface NXController : NSObject <UIGestureRecognizerDelegate, UIDocumentPickerDelegate, NXPanelActions>
@end

@implementation NXController {
    NSTimer* _scanTimer;
    CADisplayLink* _displayLink;
    NSUInteger _frame;

    __weak AVPlayerLayer* _playerLayer;
    __weak UIView* _host;  // the view whose layer holds the player layer
    UIView* _subtitleView;
    NXHUD* _hud;
    NSArray<UIGestureRecognizer*>* _gestures;
    NSArray<UIGestureRecognizer*>* _exclusive;  // Netflix's gestures wait for these to fail
    MPVolumeView* _volumeView;

    // Netflix's own screens / subtitles, found by looking, never hooked.
    // Our button in Netflix's top bar (after cast / picture in picture / lock) and
    // the Fansub menu it opens.
    UIButton* _menuButton;
    NXMenu* _menu;
    UIWindow* _menuWindow;                // the menu's own window, above Netflix's: Netflix's
                                          // gestures never see its touches; a tap outside closes it
    __weak UIView* _topAnchor;            // a Netflix top-bar button found by its label
    __weak UIView* _menuButtonMirror;     // the Netflix view whose fade our button copies
    __weak UIView* _menuButtonMirrorStop; // ...counting its opacity up to this view
    NSHashTable<UIView*>* _shifted;       // Netflix's buttons moved left to make room
    NSString* _topBarLog;
    __weak UIView* _hiddenControls;       // Netflix's controls layer, hidden while the menu is open
    __weak UIView* _hiddenBrightness;     // Netflix's brightness slider, hidden while we swipe it
    NSUInteger _brightnessSwipes;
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
    NSURL* _folder;  // opened for access at launch
    NXPick _picking;

    NXPan _pan;
    double _panStart;
    double _panTarget;
    long _panBucket;
    double _delayStart;
    CFTimeInterval _lastPreview;
    float _rateBeforeHold;
    int _misses;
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
        _netflixSubtitleLayers = [NSHashTable weakObjectsHashTable];
        _shifted = [NSHashTable weakObjectsHashTable];
        _folder = [self openSavedFolder];
        [self restoreSubtitles];
    }
    return self;
}

- (void)start {
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(becameActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(resignedActive) name:UIApplicationWillResignActiveNotification object:nil];
    [self becameActive];
}

- (void)becameActive {
    [_scanTimer invalidate];
    _scanTimer = [NSTimer scheduledTimerWithTimeInterval:kScanInterval
                                                  target:self
                                                selector:@selector(scan)
                                                userInfo:nil
                                                 repeats:YES];
    _displayLink.paused = NO;
}

- (void)resignedActive {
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
    [self placeMenuButton];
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
    CGRect frame = [layer convertRect:layer.bounds toLayer:window.layer];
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
    NXLog(@"player found: %@ in %@ (%@)", NSStringFromClass(playerLayer.class), NSStringFromClass(host.class),
          NSStringFromClass(playerLayer.player.class));

    _subtitleView = [UIView new];
    _subtitleView.userInteractionEnabled = NO;
    _subtitleView.layer.contentsGravity = kCAGravityResize;
    [host addSubview:_subtitleView];

    UIWindow* window = host.window;
    UILayoutGuide* safe = window.safeAreaLayoutGuide;

    // HUD: top left, under Netflix's title.
    _hud = [NXHUD new];
    [window addSubview:_hud];
    [NSLayoutConstraint activateConstraints:@[
        [_hud.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [_hud.topAnchor constraintEqualToAnchor:safe.topAnchor constant:72],
    ]];

    // An off-screen volume view: lets the tweak set the system volume and keeps
    // iOS's own volume popup away while the player is showing.
    _volumeView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-2000, -2000, 10, 10)];
    _volumeView.alpha = 0.01;
    [window addSubview:_volumeView];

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
    [self setNetflixSubtitlesHidden:NO];
    [self closeMenu];
    [self removeMenuButton];
    _hiddenBrightness.hidden = NO;
    _hiddenBrightness = nil;
    [self showNetflixControls];
    [_displayLink invalidate];
    _displayLink = nil;
    [_subtitleView removeFromSuperview];
    _subtitleView = nil;
    [_hud removeFromSuperview];
    _hud = nil;
    [_volumeView removeFromSuperview];
    _volumeView = nil;
    for (UIGestureRecognizer* g in _gestures) {
        [g.view removeGestureRecognizer:g];
    }
    _gestures = nil;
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
            if (v == _hud || v == _subtitleView || v == _volumeView || v == _menuButton || v.hidden || v.alpha < 0.05) {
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
    if (episode && ![episode isEqualToString:_episode]) {
        NXLog(@"Netflix shows %@", episode);
        _episode = episode;
        [self autoLoadForEpisode:episode];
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
    [_menu refresh];
}

#pragma mark - Switching between the fansub track and Netflix's

- (BOOL)hasFansub {
    return _subtitles.loaded;
}

- (NSString*)fansubTrackTitle {
    if (!_subtitles.loaded) {
        return @"Fansub Subtitles";
    }
    return [NSString stringWithFormat:@"Fansub: %@", _subtitleName.stringByDeletingPathExtension];
}

- (BOOL)trackOn {
    return _subtitles.loaded && ![NSUserDefaults.standardUserDefaults boolForKey:kOffKey];
}

- (void)setTrackOn:(BOOL)on {
    [NSUserDefaults.standardUserDefaults setBool:!on forKey:kOffKey];
    if (!on) {
        _subtitleView.layer.contents = nil;
    }
    [self setNetflixSubtitlesHidden:[self trackOn]];
    [self refreshPanel];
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
    if (![self trackOn]) {
        return;
    }
    CGRect h = _subtitlesHeading;
    if (p.x < CGRectGetMinX(h) - 30 || p.y < CGRectGetMaxY(h)) {
        return;  // not in the Subtitles column
    }
    NSString* text = [self subtitleRowAt:p in:root].text;
    if (!text.length || [text isEqualToString:@"Off"]) {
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

// Best effort: tick Netflix's own "Off" row, so its list agrees with ours. A UIKit
// list is selected through its public selection calls; a SwiftUI one through
// accessibility (as VoiceOver would). Otherwise Netflix's subtitles are only hidden.
- (void)selectNetflixOff {
    UIView* root = _panelRoot;
    if (!root.window) {
        return;
    }
    for (NXItem* item in [self screenItems]) {
        CGRect f = [root convertRect:item.frame fromView:root.window];
        if (![item.text isEqualToString:@"Off"] || CGRectGetMinX(f) < CGRectGetMinX(_subtitlesHeading) - 30 ||
            CGRectGetMinY(f) < CGRectGetMaxY(_subtitlesHeading) - 4) {
            continue;
        }
        if (item.element) {
            BOOL done = [item.element respondsToSelector:@selector(accessibilityActivate)] && [item.element accessibilityActivate];
            NXLog(@"Netflix Off via accessibility: %@", done ? @"done" : @"not accepted");
            return;
        }
        if (item.view) {
            [self selectRowContaining:item.view];
        }
        return;
    }
    NXLog(@"Netflix's Off row not found");
}
- (void)selectRowContaining:(UIView*)label {
    for (UIView* v = label; v; v = v.superview) {
        if ([v isKindOfClass:UICollectionViewCell.class]) {
            UICollectionView* list = nil;
            for (UIView* u = v.superview; u; u = u.superview) {
                if ([u isKindOfClass:UICollectionView.class]) {
                    list = (UICollectionView*)u;
                    break;
                }
            }
            NSIndexPath* path = [list indexPathForCell:(UICollectionViewCell*)v];
            if (path && [list.delegate respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)]) {
                [list selectItemAtIndexPath:path animated:NO scrollPosition:UICollectionViewScrollPositionNone];
                [list.delegate collectionView:list didSelectItemAtIndexPath:path];
                NXLog(@"Netflix subtitles set to Off");
            }
            return;
        }
        if ([v isKindOfClass:UITableViewCell.class]) {
            UITableView* list = nil;
            for (UIView* u = v.superview; u; u = u.superview) {
                if ([u isKindOfClass:UITableView.class]) {
                    list = (UITableView*)u;
                    break;
                }
            }
            NSIndexPath* path = [list indexPathForCell:(UITableViewCell*)v];
            if (path && [list.delegate respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
                [list selectRowAtIndexPath:path animated:NO scrollPosition:UITableViewScrollPositionNone];
                [list.delegate tableView:list didSelectRowAtIndexPath:path];
                NXLog(@"Netflix subtitles set to Off");
            }
            return;
        }
    }
    if ([label accessibilityActivate]) {
        NXLog(@"Netflix Off via accessibility");
        return;
    }
    NXLog(@"Netflix's Off row is not a list cell; Netflix's subtitles are only hidden");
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
        if (l == _subtitleView.layer) {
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
    if (!playerLayer || !host || !_subtitleView) {
        return;
    }
    _frame++;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self mirrorMenuButton];
    if (_frame % 6 == 0) {
        [self setNetflixSubtitlesHidden:[self trackOn]];
    }
    [self drawSubtitles:playerLayer host:host];
    [CATransaction commit];
}

- (void)drawSubtitles:(AVPlayerLayer*)playerLayer host:(UIView*)host {
    if (![self trackOn]) {
        if (_subtitleView.layer.contents) {
            _subtitleView.layer.contents = nil;
        }
        return;
    }
    CGRect video = playerLayer.videoRect;
    if (CGRectIsEmpty(video)) {
        video = playerLayer.bounds;
    }
    CGRect frame = [host.layer convertRect:video fromLayer:playerLayer];
    if (!CGRectEqualToRect(_subtitleView.frame, frame)) {
        _subtitleView.frame = frame;
    }
    if (host.subviews.lastObject != _subtitleView) {
        [host bringSubviewToFront:_subtitleView];
    }
    AVPlayerItem* item = playerLayer.player.currentItem;
    if (item && item.presentationSize.width > 0) {
        _subtitles.videoSize = item.presentationSize;
    }
    double now = CMTimeGetSeconds(playerLayer.player.currentTime);
    if (!isfinite(now)) {
        return;
    }
    CGFloat scale = MIN(UIScreen.mainScreen.scale, kMaxRenderScale);
    CGSize pixels = CGSizeMake(floor(frame.size.width * scale), floor(frame.size.height * scale));
    BOOL changed = NO;
    CGImageRef image = [_subtitles copyImageAt:now - _delay pixels:pixels changed:&changed];
    if (changed) {
        _subtitleView.layer.contents = (__bridge id)image;
    }
    if (image) {
        CGImageRelease(image);
    }
}

#pragma mark - Loading subtitles

- (NSURL*)storeFolder {
    NSURL* support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask].firstObject;
    NSURL* folder = [support URLByAppendingPathComponent:@"NXSubs/Current" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

- (void)restoreSubtitles {
    NSString* name = [NSUserDefaults.standardUserDefaults stringForKey:kCurrentKey];
    if (name) {
        [self loadURL:[[self storeFolder] URLByAppendingPathComponent:name] announce:NO];
    }
}

// Loads off the main thread (fansub files with fonts can be 30+ MB), then swaps in.
- (void)loadURL:(NSURL*)url announce:(BOOL)announce {
    _loading = YES;
    if (announce) {
        [_hud showTitle:@"Loading…" image:@"captions.bubble" fraction:-1 left:url.lastPathComponent right:nil hold:YES];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NXSubtitles* fresh = [NXSubtitles new];
        NSString* error = nil;
        BOOL ok = [fresh loadURL:url error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_loading = NO;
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
            [old unload];
            self->_subtitleName = url.lastPathComponent;
            self->_delay = [self savedDelayFor:self->_subtitleName];
            self->_subtitleView.layer.contents = nil;
            [self setNetflixSubtitlesHidden:[self trackOn]];
            if ([self trackOn]) {
                NXSynchronizeRealTrack(YES);
            }
            [self refreshPanel];
            if (announce) {
                [NXHaptics success];
                [self->_hud showTitle:[self trackOn] ? @"Subtitles on" : @"Subtitles loaded" image:@"captions.bubble.fill" fraction:-1
                                 left:url.lastPathComponent.stringByDeletingPathExtension
                                right:[NSString stringWithFormat:@"%+.1f s", self->_delay]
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

- (void)saveDelay {
    if (!_subtitleName) {
        return;
    }
    NSMutableDictionary* delays =
        [[NSUserDefaults.standardUserDefaults dictionaryForKey:kDelaysKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    delays[_subtitleName] = @(_delay);
    [NSUserDefaults.standardUserDefaults setObject:delays forKey:kDelaysKey];
    [NSUserDefaults.standardUserDefaults setDouble:_delay forKey:kLastDelayKey];
}

#pragma mark - Subtitle folder (per-episode auto-load)

- (NSURL*)openSavedFolder {
    NSData* bookmark = [NSUserDefaults.standardUserDefaults dataForKey:kFolderKey];
    if (!bookmark) {
        NXLog(@"no subtitle folder saved");
        return nil;
    }
    BOOL stale = NO;
    NSURL* url = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
    if (!url || ![url startAccessingSecurityScopedResource]) {
        NXLog(@"subtitle folder no longer reachable");
        return nil;
    }
    if (stale) {
        NSData* fresh = [url bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
        if (fresh) {
            [NSUserDefaults.standardUserDefaults setObject:fresh forKey:kFolderKey];
        }
    }
    NXLog(@"subtitle folder: %@", url.path);
    return url;
}

- (NSURL*)fileInFolderForEpisode:(NSString*)episode {
    if (!_folder) {
        return nil;
    }
    NSInteger season = [episode substringWithRange:NSMakeRange(1, 2)].integerValue;
    NSInteger number = [episode substringFromIndex:4].integerValue;
    NSString* exact = [NSString stringWithFormat:@"(?i)S0*%ld\\s*E0*%ld(?!\\d)", (long)season, (long)number];
    NSString* loose = [NSString stringWithFormat:@"(?i)(?:\\bE|\\bEp?\\.?\\s*|\\s-\\s)0*%ld(?!\\d)", (long)number];
    NSArray<NSURL*>* files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:_folder
                                                         includingPropertiesForKeys:nil
                                                                            options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                              error:nil];
    NSSet* types = [NSSet setWithArray:@[ @"ass", @"ssa", @"srt", @"vtt" ]];
    for (NSString* pattern in @[ exact, loose ]) {
        NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
        for (NSURL* f in [files sortedArrayUsingComparator:^NSComparisonResult(NSURL* a, NSURL* b) {
                 return [a.lastPathComponent compare:b.lastPathComponent];
             }]) {
            NSString* name = f.lastPathComponent;
            if ([types containsObject:name.pathExtension.lowercaseString] &&
                [re firstMatchInString:name options:0 range:NSMakeRange(0, name.length)]) {
                return f;
            }
        }
        if (season != 1) {
            break;  // "E2" alone could be another season's episode
        }
    }
    return nil;
}

- (void)autoLoadForEpisode:(NSString*)episode {
    NSURL* file = [self fileInFolderForEpisode:episode];
    if (!file) {
        if (_folder) {
            NXLog(@"no file for %@ in the subtitle folder", episode);
        }
        return;
    }
    if ([file.lastPathComponent isEqualToString:_subtitleName]) {
        return;
    }
    NXLog(@"auto-loading %@ for %@", file.lastPathComponent, episode);
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kCurrentKey];  // the folder provides it
    [self loadURL:file announce:YES];
}

#pragma mark - Gestures

- (void)installGesturesOn:(UIWindow*)window {
    UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)];
    pan.maximumNumberOfTouches = 1;

    UILongPressGestureRecognizer* hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(held:)];
    hold.minimumPressDuration = 0.5;

    UITapGestureRecognizer* twoTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(twoFingerTapped:)];
    twoTap.numberOfTouchesRequired = 2;

    UIPanGestureRecognizer* twoPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(twoFingerPanned:)];
    twoPan.minimumNumberOfTouches = 2;
    twoPan.maximumNumberOfTouches = 2;

    _gestures = @[ pan, hold, twoTap, twoPan ];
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
// failed, which happens as soon as a finger lifts without moving.
- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gesture
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer*)other {
    return [_exclusive containsObject:gesture] && ![_gestures containsObject:other] &&
           [other isKindOfClass:UITapGestureRecognizer.class] && other.view.window == _host.window;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gesture shouldReceiveTouch:(UITouch*)touch {
    if (gesture == _netflixPick) {
        return YES;
    }
    UIView* host = _host;
    if (!host || !_playerLayer || host.window != gesture.view || [self menuOpen]) {
        return NO;  // (no swipes while the Fansub menu is open)
    }
    // Netflix's buttons, sliders and menus (and our button) keep their touches.
    for (UIView* v = touch.view; v; v = v.superview) {
        if ([v isKindOfClass:UIControl.class] || [v isKindOfClass:UITableView.class] || v == _menu) {
            return NO;
        }
    }
    // Something presented over the player (a menu, our picker) is not the player.
    UIViewController* top = host.window.rootViewController;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    if (![host isDescendantOfView:top.view]) {
        return NO;
    }
    return CGRectContainsPoint(host.bounds, [touch locationInView:host]);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer*)other {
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
            // Brightness and volume start only in a strip along each screen edge;
            // vertical swipes in the middle do nothing.
            UIWindow* window = host.window;
            CGFloat screenWidth = window.bounds.size.width;
            CGFloat edgeX = [pan locationInView:window].x;
            CGFloat zone = screenWidth * kEdgeZone;
            if (fabs(v.x) > fabs(v.y) * 1.2) {
                _pan = [self duration] > 0 ? NXPanSeek : NXPanNone;
                _panStart = CMTimeGetSeconds(self.player.currentTime);
                _panTarget = _panStart;
            } else if (fabs(v.y) > fabs(v.x) && edgeX > screenWidth - zone) {
                _pan = NXPanVolume;
                _panStart = AVAudioSession.sharedInstance.outputVolume;
            } else if (fabs(v.y) > fabs(v.x) && edgeX < zone) {
                _pan = NXPanBrightness;
                _panStart = UIScreen.mainScreen.brightness;
                [self hideNetflixBrightness];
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
            if (_pan == NXPanBrightness) {
                [self showNetflixBrightnessSoon];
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

// Changing the brightness makes Netflix pop up its own brightness slider, next to
// our HUD. It is hidden while our swipe runs and shown again once Netflix's own
// pop-up would have faded.
- (void)hideNetflixBrightness {
    _brightnessSwipes++;
    if (_hiddenBrightness) {
        return;
    }
    UIView* slider = nil;
    NSMutableArray<UIView*>* stack = [NSMutableArray arrayWithObject:_host.window ?: UIView.new];
    NSUInteger visited = 0;
    while (stack.count && !slider && visited < 6000) {
        UIView* v = stack.lastObject;
        [stack removeLastObject];
        visited++;
        if ([v.accessibilityLabel isEqualToString:@"Brightness Slider"]) {
            slider = v;
        }
        [stack addObjectsFromArray:v.subviews];
    }
    // The slider and its sun icon: the largest narrow ancestor holding both.
    UIView* group = slider;
    while (group.superview && group.superview.bounds.size.width < 120 && group.superview != _host.window) {
        group = group.superview;
    }
    if (group && !group.hidden) {
        group.hidden = YES;
        _hiddenBrightness = group;
    }
}

- (void)showNetflixBrightnessSoon {
    NSUInteger swipe = _brightnessSwipes;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (swipe == self->_brightnessSwipes && self->_pan != NXPanBrightness) {
            self->_hiddenBrightness.hidden = NO;
            self->_hiddenBrightness = nil;
        }
    });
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
    if (player.rate > 0) {
        [player pause];
    } else {
        [player play];
    }
}

- (void)twoFingerPanned:(UIPanGestureRecognizer*)pan {
    if (![self trackOn]) {
        return;
    }
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            _delayStart = _delay;
            break;
        case UIGestureRecognizerStateChanged: {
            // 10 points = 0.1 s; positive delay shows lines later. A tick per 0.1 s,
            // a bump when crossing back to 0 (in sync with the file).
            double x = [pan translationInView:pan.view].x;
            double delay = round((_delayStart + x / 100.0) * 10) / 10;
            if (delay != _delay) {
                if (delay == 0 || (delay > 0) != (_delay > 0)) {
                    [NXHaptics bump];
                } else {
                    [NXHaptics tick];
                }
                _delay = delay;
            }
            [self showDelayHUD:YES];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
            [self saveDelay];
            [self refreshPanel];
            [_hud hideSoon];
            break;
        default:
            break;
    }
}

- (void)showDelayHUD:(BOOL)hold {
    [_hud showTitle:[NSString stringWithFormat:@"%+.1f s", _delay]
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
        if (v.hidden || v == _menuButton || v == _hud || v == _subtitleView) {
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
    if ([self menuOpen] && _menu.alpha > 0.5) {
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
    CGFloat width = MIN(420, bounds.width - 32);
    CGSize size = [_menu sizeForWidth:width maxHeight:maxHeight];
    [_menu.layer removeAllAnimations];
    _menu.transform = CGAffineTransformIdentity;
    _menu.layer.anchorPoint = CGPointMake(1, 0);
    _menu.frame = CGRectMake(right - size.width, top, size.width, size.height);
    if (_menu.superview != root) {
        [root addSubview:_menu];
    }
    _menu.alpha = 0;
    _menu.transform = CGAffineTransformMakeScale(0.9, 0.9);
    [UIView animateWithDuration:0.35
                          delay:0
         usingSpringWithDamping:0.85
          initialSpringVelocity:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
                         self->_menu.alpha = 1;
                         self->_menu.transform = CGAffineTransformIdentity;
                     }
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
    [self showNetflixControls];
    if (!animated) {
        [menu.layer removeAllAnimations];
        menu.alpha = 0;
        menuWindow.hidden = YES;
        return;
    }
    [UIView animateWithDuration:0.2
        animations:^{
            menu.alpha = 0;
            menu.transform = CGAffineTransformMakeScale(0.94, 0.94);
        }
        completion:^(BOOL finished) {
            if (menu.alpha < 0.01) {  // not reopened meanwhile
                menuWindow.hidden = YES;
                menu.transform = CGAffineTransformIdentity;
            }
        }];
}

#pragma mark - Fansub section actions

- (void)panelSelectOff {
    [self setTrackOn:NO];
    NXSynchronizeRealTrack(NO);
    [NXHaptics tick];
}
- (void)panelSelectTrack {
    if (!_subtitles.loaded) {
        return;
    }
    [self setTrackOn:YES];
    NXSynchronizeRealTrack(YES);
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
- (void)panelClose {
    [self closeMenu];
}

- (void)nudgeDelay:(double)step {
    _delay = isnan(step) ? 0 : round((_delay + step) * 10) / 10;
    [self saveDelay];
    [self refreshPanel];
    [NXHaptics tick];
    [self showDelayHUD:NO];
}

- (void)forgetFolder {
    NXLog(@"subtitle folder removed (Stop)");
    [_folder stopAccessingSecurityScopedResource];
    _folder = nil;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kFolderKey];
    [self refreshPanel];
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
    [_folder stopAccessingSecurityScopedResource];
    _folder = folder;  // keep the access for this run
    [NSUserDefaults.standardUserDefaults setObject:bookmark forKey:kFolderKey];
    NXLog(@"subtitle folder chosen: %@", folder.path);
    [self refreshPanel];
    [NXHaptics success];
    NSURL* match = _episode ? [self fileInFolderForEpisode:_episode] : nil;
    [_hud showTitle:@"Folder set"
              image:@"folder.fill"
           fraction:-1
               left:folder.lastPathComponent
              right:match ? _episode : nil
               hold:NO];
    if (match) {
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:kOffKey];  // choosing a folder picks its track
        _subtitleName = nil;  // force a reload even if the same name is loaded
        [self autoLoadForEpisode:_episode];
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
    NSURL* store = [self storeFolder];
    for (NSURL* old in [fm contentsOfDirectoryAtURL:store includingPropertiesForKeys:nil options:0 error:nil]) {
        [fm removeItemAtURL:old error:nil];
    }
    NSURL* kept = [store URLByAppendingPathComponent:subtitle.lastPathComponent];
    [fm copyItemAtURL:subtitle toURL:kept error:nil];
    [NSUserDefaults.standardUserDefaults setObject:kept.lastPathComponent forKey:kCurrentKey];
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kOffKey];  // an imported file is picked
    [self loadURL:kept announce:YES];
}

- (void)shareLog {
    UIActivityViewController* share = [[UIActivityViewController alloc] initWithActivityItems:@[ NXLogURL() ]
                                                                         applicationActivities:nil];
    UIViewController* host = [self topController];
    share.popoverPresentationController.sourceView = host.view;
    [host presentViewController:share animated:YES completion:nil];
}

@end

#pragma mark - A row in Netflix's real Subtitles list

// Netflix 26.7.0 exposes these option objects and methods in its shipped
// Objective-C metadata. Only arrays returned by the player/subtitle-controller
// API are changed; Netflix's manifest and stored track collections are not.
typedef struct {
    __unsafe_unretained Class cls;
    SEL selector;
    IMP original;
} NXMethodHook;

static NXMethodHook NXMethodHooks[64];
static NSUInteger NXMethodHookCount;
static __weak id NXPlayerInternal;
static __weak id NXLastSubtitleController;
static NSMutableSet* NXControllerDiscoveryLog;
static NSArray* NXLastSubtitleOptions;
static id NXFansubOption;
static id NXFansubOptionV3;
static char NXOffOptionAssociation;
static NSUInteger NXSelectingFansubOff;
static NSMutableSet* NXAvailableLogClasses;

static id NXOptionValue(id option, NSString* key) {
    @try {
        return [option valueForKey:key];
    } @catch (__unused NSException* exception) {
        return nil;
    }
}

static void NXSetOptionValue(id option, NSString* key, id value) {
    @try {
        [option setValue:value forKey:key];
    } @catch (__unused NSException* exception) {
        // A future option implementation may not expose every V3 property.
    }
}

static BOOL NXIsFansubOption(id option) {
    NSString* identifier = NXOptionValue(option, @"optionId");
    return [identifier isKindOfClass:NSString.class] && [identifier hasPrefix:@"NXSubs.Fansub"];
}

static BOOL NXIsOffOption(id option) {
    if (!option) {
        return NO;
    }
    if ([option respondsToSelector:@selector(isNoneTrack)]) {
        BOOL (*isNone)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        if (isNone(option, @selector(isNoneTrack))) {
            return YES;
        }
    }
    NSString* title = NXOptionValue(option, @"localizedDescription") ?: NXOptionValue(option, @"trackDescriptionLabel");
    return [title isEqualToString:@"Off"];
}

static id NXOffOptionIn(NSArray* options) {
    for (id option in options) {
        if (NXIsOffOption(option)) {
            return option;
        }
    }
    return nil;
}

static void NXCopyOptionProperties(id source, id destination, BOOL v3) {
    if (!source || !destination) {
        return;
    }
    NSMutableArray<NSString*>* keys = [NSMutableArray arrayWithObjects:
        @"optionIdWebVTT", @"bcp47", @"localizedDescription", @"trackDescriptionLabel",
        @"closedCaptioned", @"forcedNarrative", @"imageBased", @"noneTrack", @"hydrated",
        @"recommended", @"mediaTrackId", @"rank", nil];
    if (v3) {
        [keys addObjectsFromArray:@[ @"trackMapIndex", @"type", @"selectionGroupId", @"allowedTracks", @"selectableTracks" ]];
    }
    for (NSString* key in keys) {
        NXSetOptionValue(destination, key, NXOptionValue(source, key));
    }
}

// Return the original array plus one genuine Netflix option object. The custom
// object keeps Off's media identifiers as a safe fallback, but has a distinct
// optionId so Netflix's list and checkmark can distinguish it.
static NSArray* NXOptionsWithFansub(NSArray* options) {
    if (![options isKindOfClass:NSArray.class]) {
        return options;
    }
    id off = NXOffOptionIn(options);
    Class v3Class = NSClassFromString(@"NbpSubtitleOptionV3");
    BOOL v3 = NO;
    id existing = nil;
    for (id option in options) {
        if (NXIsFansubOption(option)) {
            existing = option;
        } else if (v3Class && [option isKindOfClass:v3Class]) {
            v3 = YES;
        }
    }

    id custom = existing;
    if (!custom) {
        if (v3) {
            if (!NXFansubOptionV3) {
                NXFansubOptionV3 = [[v3Class alloc] init];
            }
            custom = NXFansubOptionV3;
        } else {
            if (!NXFansubOption) {
                NXFansubOption = [[NSClassFromString(@"NbpSubtitleOption") alloc] init];
            }
            custom = NXFansubOption;
        }
    }
    if (!custom) {
        return options;
    }

    NXCopyOptionProperties(off, custom, v3 || custom == NXFansubOptionV3);
    if (off) {
        objc_setAssociatedObject(custom, &NXOffOptionAssociation, off, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NXSetOptionValue(custom, @"optionId", v3 ? @"NXSubs.Fansub.V3" : @"NXSubs.Fansub");
    NSString* title = [NXController.shared fansubTrackTitle];
    NXSetOptionValue(custom, @"localizedDescription", title);
    NXSetOptionValue(custom, @"trackDescriptionLabel", title);
    NXSetOptionValue(custom, @"noneTrack", @NO);
    NXSetOptionValue(custom, @"recommended", @NO);
    NXSetOptionValue(custom, @"closedCaptioned", @NO);
    NXSetOptionValue(custom, @"forcedNarrative", @NO);
    NXSetOptionValue(custom, @"imageBased", @NO);
    return existing ? options : [options arrayByAddingObject:custom];
}

static id NXFansubOptionIn(NSArray* options) {
    for (id option in options) {
        if (NXIsFansubOption(option)) {
            return option;
        }
    }
    return nil;
}

static id NXFansubOptionLike(NSArray* options) {
    return NXFansubOptionIn(NXOptionsWithFansub(options ?: @[]));
}

static IMP NXOriginalImplementation(id self, SEL selector) {
    IMP result = NULL;
    NSUInteger bestDistance = NSUIntegerMax;
    Class actual = object_getClass(self);
    for (NSUInteger i = 0; i < NXMethodHookCount; i++) {
        NXMethodHook* hook = &NXMethodHooks[i];
        if (hook->selector != selector) {
            continue;
        }
        NSUInteger distance = 0;
        for (Class cls = actual; cls; cls = class_getSuperclass(cls)) {
            if (cls == hook->cls) {
                if (distance < bestDistance) {
                    bestDistance = distance;
                    result = hook->original;
                }
                break;
            }
            distance++;
        }
    }
    return result;
}

static void NXHookMethod(Class cls, SEL selector, IMP replacement) {
    if (!cls || NXMethodHookCount >= sizeof(NXMethodHooks) / sizeof(NXMethodHooks[0])) {
        return;
    }
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        NXLog(@"real Subtitles row: %@ %@ is unavailable", NSStringFromClass(cls), NSStringFromSelector(selector));
        return;
    }
    IMP original = method_getImplementation(method);
    if (original == replacement) {
        return;
    }
    method_setImplementation(method, replacement);
    NXMethodHooks[NXMethodHookCount++] = (NXMethodHook){ cls, selector, original };
}

static NSArray* NXAvailableOptions(id self, SEL selector) {
    id (*original)(id, SEL) = (id (*)(id, SEL))NXOriginalImplementation(self, selector);
    if (!original) {
        return nil;
    }
    NSArray* options = NXOptionsWithFansub(original(self, selector));
    if (options.count) {
        NXLastSubtitleOptions = options;
    }
    if (!NXAvailableLogClasses) {
        NXAvailableLogClasses = [NSMutableSet new];
    }
    NSString* name = NSStringFromClass(object_getClass(self));
    if (![NXAvailableLogClasses containsObject:name]) {
        [NXAvailableLogClasses addObject:name];
        NXLog(@"real Subtitles row: %@ supplied %lu options of %@ (fansub included: %@)", name,
              (unsigned long)options.count, options.firstObject ? NSStringFromClass([options.firstObject class]) : @"none",
              NXFansubOptionIn(options) ? @"yes" : @"no");
    }
    return options;
}

static id NXSelectedOption(id self, SEL selector) {
    id (*original)(id, SEL) = (id (*)(id, SEL))NXOriginalImplementation(self, selector);
    if (!original) {
        return nil;
    }
    id selected = original(self, selector);
    Class internalClass = NSClassFromString(@"NFUIPlayerInternal");
    if (internalClass && [self isKindOfClass:internalClass]) {
        NXPlayerInternal = self;
    }
    if (![NXController.shared trackOn]) {
        return selected;
    }
    NSArray* basis = NXLastSubtitleOptions;
    if (!basis.count && selected) {
        basis = @[ selected ];
    }
    return NXFansubOptionLike(basis) ?: selected;
}

static void NXSelectOption(id self, SEL selector, id option) {
    void (*original)(id, SEL, id) = (void (*)(id, SEL, id))NXOriginalImplementation(self, selector);
    if (!original) {
        return;
    }
    Class internalClass = NSClassFromString(@"NFUIPlayerInternal");
    if (internalClass && [self isKindOfClass:internalClass]) {
        NXPlayerInternal = self;
    }

    if (NXIsFansubOption(option)) {
        if (![NXController.shared hasFansub]) {
            [NXController.shared panelImport];
            return;
        }
        [NXController.shared setTrackOn:YES];
        id off = objc_getAssociatedObject(option, &NXOffOptionAssociation) ?: NXOffOptionIn(NXLastSubtitleOptions);
        if (off) {
            NXLog(@"real Subtitles row selected; Netflix's Off remains selected underneath");
            NXSelectingFansubOff++;
            @try {
                original(self, selector, off);
            } @finally {
                NXSelectingFansubOff--;
            }
        } else {
            NXLog(@"real Subtitles row selected; no Off option was exposed, native subtitle layers stay hidden");
        }
        return;
    }

    // A real Netflix row, including Off, switches the fansub track off. The
    // guard excludes the Off call made by the fansub branch above as it travels
    // through the lower player hooks.
    if (!NXSelectingFansubOff) {
        [NXController.shared setTrackOn:NO];
    }
    original(self, selector, option);
}

static void NXPlayerSelectionChanged(id self, SEL selector, id player, id selected, NSArray* options) {
    void (*original)(id, SEL, id, id, NSArray*) =
        (void (*)(id, SEL, id, id, NSArray*))NXOriginalImplementation(self, selector);
    if (!original) {
        return;
    }
    NXPlayerInternal = self;
    NSArray* withFansub = NXOptionsWithFansub(options);
    if (withFansub.count) {
        NXLastSubtitleOptions = withFansub;
    }
    id shownSelection = selected;
    if ([NXController.shared trackOn]) {
        shownSelection = NXFansubOptionLike(withFansub) ?: selected;
    } else if (NXIsFansubOption(selected)) {
        shownSelection = objc_getAssociatedObject(selected, &NXOffOptionAssociation) ?: NXOffOptionIn(withFansub) ?: selected;
    }
    original(self, selector, player, shownSelection, withFansub);
}

// Hook the concrete controller returned by the player, not just the classes we
// found in static metadata. Netflix has several controller/proxy implementations,
// and the active one depends on the playback path.
static void NXHookControllerClass(Class cls) {
    if (!cls) {
        return;
    }
    if (!NXControllerDiscoveryLog) {
        NXControllerDiscoveryLog = [NSMutableSet new];
    }
    NSString* key = [@"hooks:" stringByAppendingString:NSStringFromClass(cls)];
    if ([NXControllerDiscoveryLog containsObject:key]) {
        return;
    }
    [NXControllerDiscoveryLog addObject:key];
    NXLog(@"real Subtitles row: discovering controller %@", NSStringFromClass(cls));
    NXHookMethod(cls, @selector(availableSubtitleOptions), (IMP)NXAvailableOptions);
    NXHookMethod(cls, @selector(selectedSubtitleOption), (IMP)NXSelectedOption);
    NXHookMethod(cls, @selector(selectSubtitleOption:), (IMP)NXSelectOption);
}

static id NXSubtitleAudioController(id self, SEL selector) {
    id (*original)(id, SEL) = (id (*)(id, SEL))NXOriginalImplementation(self, selector);
    if (!original) {
        return nil;
    }
    id controller = original(self, selector);
    if (controller) {
        NXLastSubtitleController = controller;
        if (!NXControllerDiscoveryLog) {
            NXControllerDiscoveryLog = [NSMutableSet new];
        }
        NSString* key = [NSString stringWithFormat:@"return:%@->%@", NSStringFromClass(object_getClass(self)),
                         NSStringFromClass(object_getClass(controller))];
        if (![NXControllerDiscoveryLog containsObject:key]) {
            [NXControllerDiscoveryLog addObject:key];
            NXLog(@"subtitleAudioController: %@ returned %@", NSStringFromClass(object_getClass(self)),
                  NSStringFromClass(object_getClass(controller)));
        }
        NXHookControllerClass(object_getClass(controller));
    }
    return controller;
}

static void NXInstallRealTrackHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class internal = NSClassFromString(@"NFUIPlayerInternal");
        NXHookMethod(internal, @selector(setSubtitleOption:), (IMP)NXSelectOption);
        NXHookMethod(internal, @selector(currentSubtitleOption), (IMP)NXSelectedOption);
        NXHookMethod(internal, @selector(playerController:subtitleOptionChanged:forAvailableSubtitleOptions:),
                     (IMP)NXPlayerSelectionChanged);

        for (NSString* name in @[ @"AudioSubtitleManager", @"AudioSubtitleManagerV3", @"SP2", @"PlaygraphPathPlayer", @"OfflinePlayback" ]) {
            NXHookControllerClass(NSClassFromString(name));
        }

        // Log the actual controller returned through each player implementation.
        for (NSString* name in @[ @"_TtC3Nbp10PlayerImpl", @"NFStreamingPlayer", @"PGPlayer", @"PlaygraphPlayer",
                                  @"PlaygraphPathPlayer", @"DelegatingNFPlayer", @"NFOfflinePlayer", @"NFPlayerBase", @"SP2" ]) {
            NXHookMethod(NSClassFromString(name), @selector(subtitleAudioController), (IMP)NXSubtitleAudioController);
        }

        // Some Swift controller variants are registered under module-specific
        // names that are not useful hard-coded API. Discover those at runtime.
        int count = objc_getClassList(NULL, 0);
        Class* classes = (Class*)malloc(sizeof(Class) * MAX(count, 1));
        if (classes) {
            count = objc_getClassList(classes, count);
            for (int i = 0; i < count; i++) {
                const char* name = class_getName(classes[i]);
                if (name && (strstr(name, "SubtitleAudioController") || strstr(name, "AudioSubtitleManager"))) {
                    NXHookControllerClass(classes[i]);
                }
            }
            free(classes);
        }
        NXLog(@"real Subtitles row: installed %lu method hooks", (unsigned long)NXMethodHookCount);
    });
}

// Keep the real row in sync when the settings panel or an import changes the
// track. Going through setSubtitleOption: also lets Netflix publish its normal
// selection callback and redraw its own list.
static void NXSynchronizeRealTrack(BOOL fansubOn) {
    id target = NXPlayerInternal ?: NXLastSubtitleController;
    if (!target) {
        if (fansubOn) {
            [NXController.shared selectNetflixOff];
        }
        return;
    }
    id custom = NXFansubOptionLike(NXLastSubtitleOptions);
    id option = fansubOn ? custom : objc_getAssociatedObject(custom, &NXOffOptionAssociation) ?: NXOffOptionIn(NXLastSubtitleOptions);
    if (!fansubOn && !option && [target respondsToSelector:@selector(subtitleOptionForOff)]) {
        id (*message)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
        option = message(target, @selector(subtitleOptionForOff));
    }
    if (option) {
        void (*setOption)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
        setOption(target, NXPlayerInternal ? @selector(setSubtitleOption:) : @selector(selectSubtitleOption:), option);
    } else if (fansubOn) {
        [NXController.shared selectNetflixOff];
    }
}

__attribute__((constructor)) static void NXInit(void) {
    @autoreleasepool {
        NXLog(@"loaded into %@ %@", NSBundle.mainBundle.bundleIdentifier,
              [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
        NXInstallRealTrackHooks();
        dispatch_async(dispatch_get_main_queue(), ^{
            [NXController.shared start];
        });
    }
}
