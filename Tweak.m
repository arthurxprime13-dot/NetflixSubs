//  NXSubs: your own subtitles and Outplayer-style gestures in Netflix.
//
//  Netflix plays video through AVFoundation (AVPlayer + AVPlayerLayer). This
//  tweak does not hook any Netflix method: twice a second it looks through the
//  app's windows for a visible AVPlayerLayer, and while one is on screen it
//    - draws the loaded subtitle file over the picture with libass, timed from
//      the AVPlayer's current time (plus an adjustable delay), and hides Netflix's
//      own subtitle layer meanwhile (unless "show both" is chosen);
//    - shows a subtitles button at the right edge whenever Netflix's controls show;
//    - with a subtitle folder chosen, loads the file for the episode Netflix shows
//      ("S1:E2" -> a file named ...S01E02...);
//    - adds gesture recognizers to the window, next to Netflix's own:
//        swipe left / right            seek (Outplayer-style HUD)
//        swipe up / down, right side   volume
//        swipe up / down, left side    brightness
//        tap and hold                  2x speed while held
//        two-finger tap                play / pause
//        two-finger swipe left / right subtitle delay
//        two-finger hold               subtitle menu (same as the button)
//    - with haptics for all of the above.
//  Taps, Netflix's buttons and its scrubber are left to Netflix.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "NXSubtitles.h"
#import "NXHUD.h"
#import "NXLog.h"

static const NSTimeInterval kScanInterval = 0.5;
static const double kSeekSpanMax = 180;  // seconds for a swipe across the whole screen
static const NSTimeInterval kPreviewInterval = 0.15;
static const CGFloat kMaxRenderScale = 2;
static const NSTimeInterval kFallbackButtonTime = 4;

static NSString* const kDelaysKey = @"NXSubsDelays";          // { subtitle file name : seconds }
static NSString* const kLastDelayKey = @"NXSubsLastDelay";    // starting delay for new files
static NSString* const kCurrentKey = @"NXSubsCurrentName";    // manually loaded file, restored at launch
static NSString* const kFolderKey = @"NXSubsFolderBookmark";  // folder for per-episode auto-loading
static NSString* const kShowNetflixKey = @"NXSubsShowNetflix";
static NSString* const kHintKey = @"NXSubsHintShown2";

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

#pragma mark - Controller

@interface NXController : NSObject <UIGestureRecognizerDelegate, UIDocumentPickerDelegate>
@end

@implementation NXController {
    NSTimer* _scanTimer;
    CADisplayLink* _displayLink;
    NSUInteger _frame;

    __weak AVPlayerLayer* _playerLayer;
    __weak UIView* _host;  // the view whose layer holds the player layer
    UIView* _subtitleView;
    NXHUD* _hud;
    UIVisualEffectView* _button;
    NSArray<UIGestureRecognizer*>* _gestures;
    MPVolumeView* _volumeView;

    // Netflix's own controls / subtitles, found by looking, never hooked.
    __weak UIView* _controlsAnchor;  // a Netflix control that is visible exactly when its controls are
    NSHashTable<CALayer*>* _netflixSubtitleLayers;
    CFTimeInterval _attachedAt;
    CFTimeInterval _fallbackButtonUntil;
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
    if (!best) {
        [self diagnoseIfStuck];
        return;
    }
    [self lookAtNetflixViews];
    [self findNetflixSubtitleLayers];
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

    // Subtitles button: right edge, middle, across from Netflix's brightness slider.
    _button = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    _button.translatesAutoresizingMaskIntoConstraints = NO;
    _button.layer.cornerRadius = 24;
    _button.clipsToBounds = YES;
    _button.alpha = 0;
    UIButton* tap = [UIButton buttonWithType:UIButtonTypeSystem];
    tap.translatesAutoresizingMaskIntoConstraints = NO;
    tap.tintColor = UIColor.whiteColor;
    UIImageSymbolConfiguration* config =
        [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightSemibold];
    [tap setImage:[UIImage systemImageNamed:@"captions.bubble.fill" withConfiguration:config] forState:UIControlStateNormal];
    tap.accessibilityLabel = @"Your subtitles";
    [tap addTarget:self action:@selector(buttonTapped) forControlEvents:UIControlEventTouchUpInside];
    [_button.contentView addSubview:tap];
    [window addSubview:_button];
    [NSLayoutConstraint activateConstraints:@[
        [_button.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [_button.centerYAnchor constraintEqualToAnchor:window.centerYAnchor],
        [_button.widthAnchor constraintEqualToConstant:48],
        [_button.heightAnchor constraintEqualToConstant:48],
        [tap.leadingAnchor constraintEqualToAnchor:_button.contentView.leadingAnchor],
        [tap.trailingAnchor constraintEqualToAnchor:_button.contentView.trailingAnchor],
        [tap.topAnchor constraintEqualToAnchor:_button.contentView.topAnchor],
        [tap.bottomAnchor constraintEqualToAnchor:_button.contentView.bottomAnchor],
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
            [self->_hud showTitle:@"Subtitles" image:@"captions.bubble.fill" fraction:-1
                             left:@"button on the right" right:nil hold:NO];
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self logScreen];
    });
}

- (void)detach {
    [self setNetflixSubtitlesHidden:NO];
    [_displayLink invalidate];
    _displayLink = nil;
    [_subtitleView removeFromSuperview];
    _subtitleView = nil;
    [_hud removeFromSuperview];
    _hud = nil;
    [_button removeFromSuperview];
    _button = nil;
    [_volumeView removeFromSuperview];
    _volumeView = nil;
    for (UIGestureRecognizer* g in _gestures) {
        [g.view removeGestureRecognizer:g];
    }
    _gestures = nil;
    _playerLayer = nil;
    _host = nil;
    _controlsAnchor = nil;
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

// One walk over the player window's views: the "Audio & Subtitles" control (its
// visibility tells when Netflix's controls are up) and the "S1:E2" title.
- (void)lookAtNetflixViews {
    UIWindow* window = _host.window;
    if (!window) {
        return;
    }
    static NSRegularExpression* episodePattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        episodePattern = [NSRegularExpression regularExpressionWithPattern:@"\\bS(\\d+)\\s*:\\s*E(\\d+)\\b" options:0 error:nil];
    });
    UIView* anchor = nil;
    NSString* episode = nil;
    NSMutableArray<UIView*>* stack = [NSMutableArray arrayWithObject:window];
    NSUInteger visited = 0;
    while (stack.count && visited < 4000) {
        UIView* v = stack.lastObject;
        [stack removeLastObject];
        visited++;
        if (v == _hud || v == _button || v == _subtitleView || v == _volumeView) {
            continue;
        }
        NSString* text = NXTextOf(v);
        if (text.length) {
            if (!anchor && [text rangeOfString:@"Subtitles" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                anchor = v;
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
        [stack addObjectsFromArray:v.subviews];
    }
    _controlsAnchor = anchor;
    if (episode && ![episode isEqualToString:_episode]) {
        NXLog(@"Netflix shows %@", episode);
        _episode = episode;
        [self autoLoadForEpisode:episode];
    }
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
    NXLog(@"controls anchor: %@; Netflix subtitle layers: %lu", NSStringFromClass([_controlsAnchor class]),
          (unsigned long)_netflixSubtitleLayers.count);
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

- (BOOL)showNetflixToo {
    return [NSUserDefaults.standardUserDefaults boolForKey:kShowNetflixKey];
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
    if (_frame % 6 == 0) {
        [self setNetflixSubtitlesHidden:_subtitles.loaded && ![self showNetflixToo]];
        [self updateButton];
    }
    [self drawSubtitles:playerLayer host:host];
    [CATransaction commit];
}

- (void)updateButton {
    BOOL show;
    UIView* anchor = _controlsAnchor;
    if (anchor) {
        show = NXVisible(anchor);
    } else {
        // Netflix's controls not recognised: show after a tap, for a few seconds.
        show = CACurrentMediaTime() < _fallbackButtonUntil;
    }
    CGFloat alpha = show ? 1 : 0;
    if (_button.alpha != alpha) {
        [UIView animateWithDuration:0.2 animations:^{
            self->_button.alpha = alpha;
        }];
    }
    _button.userInteractionEnabled = show;
    [_button.superview bringSubviewToFront:_button];
}

- (void)drawSubtitles:(AVPlayerLayer*)playerLayer host:(UIView*)host {
    if (!_subtitles.loaded) {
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
            if (announce) {
                [NXHaptics success];
                [self->_hud showTitle:@"Subtitles on" image:@"captions.bubble.fill" fraction:-1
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

- (void)turnOffSubtitles {
    [_subtitles unload];
    _subtitleName = nil;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kCurrentKey];
    [NSFileManager.defaultManager removeItemAtURL:[self storeFolder] error:nil];
    _subtitleView.layer.contents = nil;
    [self setNetflixSubtitlesHidden:NO];
    [NXHaptics bump];
    [_hud showTitle:@"Subtitles off" image:@"captions.bubble" fraction:-1 left:nil right:nil hold:NO];
}

#pragma mark - Subtitle folder (per-episode auto-load)

- (NSURL*)openSavedFolder {
    NSData* bookmark = [NSUserDefaults.standardUserDefaults dataForKey:kFolderKey];
    if (!bookmark) {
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

    UITapGestureRecognizer* tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapped:)];

    UITapGestureRecognizer* twoTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(twoFingerTapped:)];
    twoTap.numberOfTouchesRequired = 2;

    UIPanGestureRecognizer* twoPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(twoFingerPanned:)];
    twoPan.minimumNumberOfTouches = 2;
    twoPan.maximumNumberOfTouches = 2;

    UILongPressGestureRecognizer* twoHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                                         action:@selector(twoFingerHeld:)];
    twoHold.numberOfTouchesRequired = 2;
    twoHold.minimumPressDuration = 0.6;

    _gestures = @[ pan, hold, tap, twoTap, twoPan, twoHold ];
    for (UIGestureRecognizer* g in _gestures) {
        g.delegate = self;
        g.cancelsTouchesInView = NO;  // Netflix keeps getting its touches
        g.delaysTouchesEnded = NO;
        [window addGestureRecognizer:g];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gesture shouldReceiveTouch:(UITouch*)touch {
    UIView* host = _host;
    if (!host || !_playerLayer || host.window != gesture.view) {
        return NO;
    }
    // Netflix's buttons, sliders and menus (and our button) keep their touches.
    for (UIView* v = touch.view; v; v = v.superview) {
        if ([v isKindOfClass:UIControl.class] || [v isKindOfClass:UITableView.class] || v == _button) {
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

- (void)tapped:(UITapGestureRecognizer*)tap {
    // Only matters when Netflix's controls could not be recognised.
    if (!_controlsAnchor) {
        _fallbackButtonUntil = CACurrentMediaTime() < _fallbackButtonUntil ? 0 : CACurrentMediaTime() + kFallbackButtonTime;
    }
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
            CGPoint start = [pan locationInView:host];
            if (fabs(v.x) > fabs(v.y) * 1.2) {
                _pan = [self duration] > 0 ? NXPanSeek : NXPanNone;
                _panStart = CMTimeGetSeconds(self.player.currentTime);
                _panTarget = _panStart;
            } else if (fabs(v.y) > fabs(v.x) && start.x > size.width * 0.6) {
                _pan = NXPanVolume;
                _panStart = AVAudioSession.sharedInstance.outputVolume;
            } else if (fabs(v.y) > fabs(v.x) && start.x < size.width * 0.4) {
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
            [self hapticFor:volume step:0.05 min:0 max:1];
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
            [self hapticFor:brightness step:0.05 min:0 max:1];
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
        [_hud showTitle:@"Paused" image:@"pause.fill" fraction:-1 left:nil right:nil hold:NO];
    } else {
        [player play];
        [_hud showTitle:@"Playing" image:@"play.fill" fraction:-1 left:nil right:nil hold:NO];
    }
}

- (void)twoFingerPanned:(UIPanGestureRecognizer*)pan {
    if (!_subtitles.loaded) {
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

- (void)twoFingerHeld:(UILongPressGestureRecognizer*)hold {
    if (hold.state == UIGestureRecognizerStateBegan) {
        [self showMenu];
    }
}

- (void)buttonTapped {
    [self showMenu];
}

#pragma mark - Menu

- (UIViewController*)topController {
    UIViewController* top = _host.window.rootViewController ?: [self windows].firstObject.rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

- (void)showMenu {
    UIViewController* host = [self topController];
    if (!host || [host isKindOfClass:UIAlertController.class] ||
        [host isKindOfClass:UIDocumentPickerViewController.class]) {
        return;
    }
    [NXHaptics bump];
    BOOL loaded = _subtitles.loaded;
    NSMutableArray* lines = [NSMutableArray array];
    if (loaded) {
        [lines addObject:[NSString stringWithFormat:@"Delay %+.1f s", _delay]];
    }
    if (_folder) {
        [lines addObject:[NSString stringWithFormat:@"Folder \"%@\" loads each episode%@", _folder.lastPathComponent,
                                                    _episode ? [NSString stringWithFormat:@" (now %@)", _episode] : @""]];
    }
    if (!loaded && !_folder) {
        [lines addObject:@"Load an .ass, .srt or .vtt file, or choose a folder of them to load each episode "
                         @"automatically."];
    }
    UIAlertController* menu =
        [UIAlertController alertControllerWithTitle:loaded ? _subtitleName.stringByDeletingPathExtension : @"Your subtitles"
                                            message:[lines componentsJoinedByString:@"\n"]
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    void (^add)(NSString*, UIAlertActionStyle, void (^)(void)) = ^(NSString* title, UIAlertActionStyle style, void (^run)(void)) {
        [menu addAction:[UIAlertAction actionWithTitle:title style:style handler:^(UIAlertAction* a) {
                  run();
              }]];
    };
    add(@"Load Subtitle File…", UIAlertActionStyleDefault, ^{
        [weakSelf showPicker:NXPickSubtitles];
    });
    add(_folder ? @"Change Subtitle Folder…" : @"Choose Subtitle Folder…", UIAlertActionStyleDefault, ^{
        [weakSelf showPicker:NXPickFolder];
    });
    if (loaded) {
        add(@"Delay −0.5 s (earlier)", UIAlertActionStyleDefault, ^{
            [weakSelf nudgeDelay:-0.5];
        });
        add(@"Delay +0.5 s (later)", UIAlertActionStyleDefault, ^{
            [weakSelf nudgeDelay:0.5];
        });
        add(@"Reset Delay", UIAlertActionStyleDefault, ^{
            [weakSelf nudgeDelay:NAN];
        });
        add([self showNetflixToo] ? @"Hide Netflix's Subtitles" : @"Show Netflix's Subtitles Too", UIAlertActionStyleDefault, ^{
            [weakSelf toggleNetflixSubtitles];
        });
        add(@"Turn Off Subtitles", UIAlertActionStyleDestructive, ^{
            [weakSelf turnOffSubtitles];
        });
    }
    if (_folder) {
        add(@"Stop Using the Folder", UIAlertActionStyleDestructive, ^{
            [weakSelf forgetFolder];
        });
    }
    add(@"Share Debug Log", UIAlertActionStyleDefault, ^{
        [weakSelf shareLog];
    });
    [menu addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    menu.popoverPresentationController.sourceView = host.view;
    menu.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMaxX(host.view.bounds) - 40,
                                                               CGRectGetMidY(host.view.bounds), 1, 1);
    [host presentViewController:menu animated:YES completion:nil];
}

- (void)nudgeDelay:(double)step {
    _delay = isnan(step) ? 0 : round((_delay + step) * 10) / 10;
    [self saveDelay];
    [NXHaptics tick];
    [self showDelayHUD:NO];
}

- (void)toggleNetflixSubtitles {
    BOOL show = ![self showNetflixToo];
    [NSUserDefaults.standardUserDefaults setBool:show forKey:kShowNetflixKey];
    [self setNetflixSubtitlesHidden:!show];
    [NXHaptics tick];
    [_hud showTitle:show ? @"Netflix's subtitles shown" : @"Netflix's subtitles hidden"
              image:show ? @"eye" : @"eye.slash"
           fraction:-1
               left:nil
              right:nil
               hold:NO];
}

- (void)forgetFolder {
    [_folder stopAccessingSecurityScopedResource];
    _folder = nil;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kFolderKey];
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
    [NXHaptics success];
    NSURL* match = _episode ? [self fileInFolderForEpisode:_episode] : nil;
    [_hud showTitle:@"Folder set"
              image:@"folder.fill"
           fraction:-1
               left:folder.lastPathComponent
              right:match ? _episode : nil
               hold:NO];
    if (match) {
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

__attribute__((constructor)) static void NXInit(void) {
    @autoreleasepool {
        NXLog(@"loaded into %@ %@", NSBundle.mainBundle.bundleIdentifier,
              [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
        dispatch_async(dispatch_get_main_queue(), ^{
            [NXController.shared start];
        });
    }
}
