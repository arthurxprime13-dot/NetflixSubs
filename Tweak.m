//  NXSubs: your own subtitles and Outplayer-style gestures in Netflix.
//
//  Netflix plays video through AVFoundation (AVPlayer + AVPlayerLayer). This
//  tweak does not hook any Netflix method: twice a second it looks through the
//  app's windows for a visible AVPlayerLayer, and while one is on screen it
//    - draws the loaded subtitle file over the picture with libass, timed from
//      the AVPlayer's current time (plus an adjustable delay);
//    - adds gesture recognizers to the window, next to Netflix's own:
//        swipe left / right            seek (Outplayer-style HUD)
//        swipe up / down, right side   volume
//        swipe up / down, left side    brightness
//        tap and hold                  2x speed while held
//        two-finger tap                play / pause
//        two-finger swipe left / right subtitle delay
//        two-finger hold               subtitle menu (load file, delay, off, log)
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
static NSString* const kDelaysKey = @"NXSubsDelays";      // { subtitle file name : seconds }
static NSString* const kCurrentKey = @"NXSubsCurrentName";  // name of the restored file
static NSString* const kHintKey = @"NXSubsHintShown";

typedef NS_ENUM(NSInteger, NXPan) {
    NXPanNone,
    NXPanSeek,
    NXPanVolume,
    NXPanBrightness,
};

@interface NXController : NSObject <UIGestureRecognizerDelegate, UIDocumentPickerDelegate>
@end

@implementation NXController {
    NSTimer* _scanTimer;
    CADisplayLink* _displayLink;

    __weak AVPlayerLayer* _playerLayer;
    __weak UIView* _host;  // the view whose layer holds the player layer
    UIView* _subtitleView;
    NXHUD* _hud;
    __weak UIWindow* _gestureWindow;
    NSArray<UIGestureRecognizer*>* _gestures;
    MPVolumeView* _volumeView;

    NXSubtitles* _subtitles;
    double _delay;

    NXPan _pan;
    double _panStart;
    double _panTarget;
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
    }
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
    NXLog(@"player found: %@ in %@ (%@)", NSStringFromClass(playerLayer.class), NSStringFromClass(host.class),
          NSStringFromClass(playerLayer.player.class));

    _subtitleView = [UIView new];
    _subtitleView.userInteractionEnabled = NO;
    _subtitleView.layer.contentsGravity = kCAGravityResize;
    [host addSubview:_subtitleView];

    UIWindow* window = host.window;
    _hud = [NXHUD new];
    [window addSubview:_hud];
    [NSLayoutConstraint activateConstraints:@[
        [_hud.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
        [_hud.topAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.topAnchor constant:16],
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
            [self->_hud showTitle:@"Hold two fingers" image:@"captions.bubble.fill" fraction:-1
                             left:@"for your subtitles" right:nil hold:NO];
        });
    }
}

- (void)detach {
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
    _gestureWindow = nil;
    _playerLayer = nil;
    _host = nil;
    _pan = NXPanNone;
}

#pragma mark - Subtitles

- (void)tick {
    AVPlayerLayer* playerLayer = _playerLayer;
    UIView* host = _host;
    if (!playerLayer || !host || !_subtitleView) {
        return;
    }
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
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!CGRectEqualToRect(_subtitleView.frame, frame)) {
        _subtitleView.frame = frame;
    }
    [host bringSubviewToFront:_subtitleView];

    AVPlayerItem* item = playerLayer.player.currentItem;
    if (item && item.presentationSize.width > 0) {
        _subtitles.videoSize = item.presentationSize;
    }
    double now = CMTimeGetSeconds(playerLayer.player.currentTime);
    if (isfinite(now)) {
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
    [CATransaction commit];
}

- (NSURL*)storeFolder {
    NSURL* support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask].firstObject;
    NSURL* folder = [support URLByAppendingPathComponent:@"NXSubs/Current" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

// The last loaded file is kept, so it is still there after Netflix restarts.
- (void)restoreSubtitles {
    NSString* name = [NSUserDefaults.standardUserDefaults stringForKey:kCurrentKey];
    if (!name) {
        return;
    }
    NSURL* url = [[self storeFolder] URLByAppendingPathComponent:name];
    NSString* error = nil;
    if ([_subtitles loadURL:url error:&error]) {
        _delay = [self savedDelayFor:name];
    } else {
        NXLog(@"could not restore %@: %@", name, error);
    }
}

- (double)savedDelayFor:(NSString*)name {
    NSDictionary* delays = [NSUserDefaults.standardUserDefaults dictionaryForKey:kDelaysKey];
    return [delays[name] doubleValue];
}

- (void)saveDelay {
    if (!_subtitles.name) {
        return;
    }
    NSMutableDictionary* delays =
        [[NSUserDefaults.standardUserDefaults dictionaryForKey:kDelaysKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    delays[_subtitles.name] = @(_delay);
    [NSUserDefaults.standardUserDefaults setObject:delays forKey:kDelaysKey];
}

- (void)turnOffSubtitles {
    [_subtitles unload];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kCurrentKey];
    [NSFileManager.defaultManager removeItemAtURL:[self storeFolder] error:nil];
    _subtitleView.layer.contents = nil;
    [_hud showTitle:@"Subtitles off" image:@"captions.bubble" fraction:-1 left:nil right:nil hold:NO];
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

    UILongPressGestureRecognizer* twoHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                                         action:@selector(twoFingerHeld:)];
    twoHold.numberOfTouchesRequired = 2;
    twoHold.minimumPressDuration = 0.6;

    _gestures = @[ pan, hold, twoTap, twoPan, twoHold ];
    for (UIGestureRecognizer* g in _gestures) {
        g.delegate = self;
        g.cancelsTouchesInView = NO;  // Netflix keeps getting its touches
        [window addGestureRecognizer:g];
    }
    _gestureWindow = window;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gesture shouldReceiveTouch:(UITouch*)touch {
    UIView* host = _host;
    if (!host || !_playerLayer || host.window != gesture.view) {
        return NO;
    }
    // Netflix's buttons, sliders and menus keep their touches.
    for (UIView* v = touch.view; v; v = v.superview) {
        if ([v isKindOfClass:UIControl.class] || [v isKindOfClass:UITableView.class]) {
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
        CMTimeRange r = range.CMTimeRangeValue;
        double end = CMTimeGetSeconds(CMTimeRangeGetEnd(r));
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

- (void)panMoved:(CGPoint)move size:(CGSize)size {
    switch (_pan) {
        case NXPanSeek: {
            double duration = [self duration];
            double span = MIN(MAX(duration, 1), kSeekSpanMax);
            _panTarget = MAX(0, MIN(duration, _panStart + move.x / size.width * span));
            double offset = _panTarget - _panStart;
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
        [_hud showTitle:@"2×" image:@"forward.fill" fraction:-1 left:nil right:nil hold:YES];
    } else if (hold.state == UIGestureRecognizerStateEnded || hold.state == UIGestureRecognizerStateCancelled ||
               hold.state == UIGestureRecognizerStateFailed) {
        player.rate = _rateBeforeHold > 0 ? _rateBeforeHold : 0;
        [_hud hideSoon];
    }
}

- (void)twoFingerTapped:(UITapGestureRecognizer*)tap {
    AVPlayer* player = self.player;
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
            // 10 points = 0.1 s; positive delay shows lines later.
            double x = [pan translationInView:pan.view].x;
            _delay = round((_delayStart + x / 100.0) * 10) / 10;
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
               left:_delay > 0 ? @"Subtitles later" : (_delay < 0 ? @"Subtitles earlier" : @"In sync")
              right:nil
               hold:hold];
}

- (void)twoFingerHeld:(UILongPressGestureRecognizer*)hold {
    if (hold.state == UIGestureRecognizerStateBegan) {
        [self showMenu];
    }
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
    NSString* title = _subtitles.loaded ? _subtitles.name : @"No subtitles loaded";
    NSString* message = _subtitles.loaded
                            ? [NSString stringWithFormat:@"Delay %+.1f s. Turn Netflix's own subtitles off.", _delay]
                            : @"Load an .ass, .srt or .vtt file. You can pick font files together with it.";
    UIAlertController* menu = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [menu addAction:[UIAlertAction actionWithTitle:@"Load Subtitles…"
                                             style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction* a) {
                                               [weakSelf showPicker];
                                           }]];
    if (_subtitles.loaded) {
        [menu addAction:[UIAlertAction actionWithTitle:@"Delay −0.5 s (earlier)"
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction* a) {
                                                   [weakSelf nudgeDelay:-0.5];
                                               }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"Delay +0.5 s (later)"
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction* a) {
                                                   [weakSelf nudgeDelay:0.5];
                                               }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"Reset Delay"
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction* a) {
                                                   [weakSelf nudgeDelay:NAN];
                                               }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"Turn Off Subtitles"
                                                 style:UIAlertActionStyleDestructive
                                               handler:^(UIAlertAction* a) {
                                                   [weakSelf turnOffSubtitles];
                                               }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"Share Debug Log"
                                             style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction* a) {
                                               [weakSelf shareLog];
                                           }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    menu.popoverPresentationController.sourceView = host.view;
    menu.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(host.view.bounds),
                                                               CGRectGetMidY(host.view.bounds), 1, 1);
    [host presentViewController:menu animated:YES completion:nil];
}

- (void)nudgeDelay:(double)step {
    _delay = isnan(step) ? 0 : round((_delay + step) * 10) / 10;
    [self saveDelay];
    [self showDelayHUD:NO];
}

- (void)showPicker {
    UIDocumentPickerViewController* picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ UTTypeItem ] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    [[self topController] presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController*)controller didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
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
        if (fonts) {
            // Reload the current file so libass sees the new fonts.
            NSString* name = [NSUserDefaults.standardUserDefaults stringForKey:kCurrentKey];
            if (name) {
                [_subtitles loadURL:[[self storeFolder] URLByAppendingPathComponent:name] error:nil];
            }
        }
        [_hud showTitle:fonts ? [NSString stringWithFormat:@"%lu fonts added", (unsigned long)fonts] : @"No subtitle file"
                  image:@"textformat"
               fraction:-1
                   left:nil
                  right:nil
                   hold:NO];
        return;
    }
    // Keep a copy so the subtitles come back after Netflix restarts.
    NSURL* folder = [self storeFolder];
    for (NSURL* old in [fm contentsOfDirectoryAtURL:folder includingPropertiesForKeys:nil options:0 error:nil]) {
        [fm removeItemAtURL:old error:nil];
    }
    NSURL* kept = [folder URLByAppendingPathComponent:subtitle.lastPathComponent];
    [fm copyItemAtURL:subtitle toURL:kept error:nil];

    NSString* error = nil;
    if (![_subtitles loadURL:kept error:&error]) {
        [_hud showTitle:@"Could not load" image:@"exclamationmark.triangle.fill" fraction:-1 left:error right:nil hold:NO];
        return;
    }
    [NSUserDefaults.standardUserDefaults setObject:kept.lastPathComponent forKey:kCurrentKey];
    _delay = [self savedDelayFor:kept.lastPathComponent];
    _subtitleView.layer.contents = nil;
    [_hud showTitle:@"Subtitles on"
              image:@"captions.bubble.fill"
           fraction:-1
               left:fonts ? [NSString stringWithFormat:@"+%lu fonts", (unsigned long)fonts] : nil
              right:nil
               hold:NO];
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
