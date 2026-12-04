//  See NXZoom.h.

#import "NXZoom.h"
#import "NXLog.h"
#import "NXZoomMath.h"

static const double kNetflixChanged = 0.02;  // log of the ratio: Netflix resized its picture
static const NSTimeInterval kSettle = 0.25;  // the move onto a level

CGRect NXUnzoomed(CGRect rect, CALayer* layer, CALayer* root) {
    if (layer == root) {
        return rect;
    }
    while (layer.superlayer && layer.superlayer != root) {
        rect = [layer.superlayer convertRect:rect fromLayer:layer];
        layer = layer.superlayer;
    }
    if (!layer.superlayer) {
        return rect;
    }
    // The last step by hand, leaving out root.sublayerTransform.
    CGRect bounds = layer.bounds;
    CGFloat x = bounds.origin.x + layer.anchorPoint.x * bounds.size.width;
    CGFloat y = bounds.origin.y + layer.anchorPoint.y * bounds.size.height;
    rect = CGRectApplyAffineTransform(CGRectOffset(rect, -x, -y), layer.affineTransform);
    return CGRectOffset(rect, layer.position.x, layer.position.y);
}

// The picture as Netflix has it, measured.
typedef struct {
    NXZoomLevels levels;
    CGRect video;    // in the player view's layer
    CGSize screen;
    double netflix;  // Netflix's scale (fitted to the screen = 1)
    CGPoint offset;  // its middle from the screen's, window points
} NXPicture;

@implementation NXZoom {
    __weak AVPlayerLayer* _playerLayer;
    __weak UIView* _host;
    BOOL _zoomed;
    double _scale;         // fitted to the screen = 1
    CGPoint _offset;       // the picture's middle from the screen's
    NXLevelKind _level;    // the level held, NXLevelNone for a size in between
    double _netflix;       // Netflix's scale under the zoom (NAN: not seen yet)
    int _changed;          // refreshes in a row with another Netflix scale
    BOOL _applied;         // the player view's layer carries our transform
    CGAffineTransform _transform;
    BOOL _pinching, _dragging;
    double _startScale;
    CGPoint _startOffset, _startFinger;
    int _reach;
    NXLevelKind _reachKind;
    int _logs;
}

- (instancetype)init {
    if ((self = [super init])) {
        _netflix = NAN;
        _reach = -1;
        _reachKind = NXLevelNone;
        _transform = CGAffineTransformIdentity;
    }
    return self;
}

- (void)attach:(AVPlayerLayer*)playerLayer host:(UIView*)host {
    _playerLayer = playerLayer;
    _host = host;
    _netflix = NAN;
    _changed = 0;
}

- (void)detach {
    _pinching = _dragging = NO;
    [self removeTransform];
    _playerLayer = nil;
    _host = nil;
}

- (BOOL)zoomed {
    return _applied;
}

- (BOOL)pinching {
    return _pinching;
}

- (double)factor {
    return _applied ? _transform.a : 1;
}

- (int)reach {
    return _reach;
}

- (NSString*)title {
    switch (_reach >= 0 ? _reachKind : NXLevelNone) {
        case NXLevelSafe:
            return @"Fit in Safe Area";
        case NXLevelFit:
            return @"Fit";
        case NXLevelFill:
            return @"Fill Screen";
        case NXLevelNetflix:
            return @"Netflix's Size";
        case NXLevelNone:
            break;
    }
    return [NSString stringWithFormat:@"%.0f%%", _scale * 100];
}

- (NSString*)symbol {
    if (_reach >= 0) {
        return _reachKind == NXLevelFill ? @"arrow.up.left.and.arrow.down.right" : @"arrow.down.right.and.arrow.up.left";
    }
    return @"plus.magnifyingglass";
}

- (BOOL)measure:(NXPicture*)p {
    AVPlayerLayer* playerLayer = _playerLayer;
    UIView* host = _host;
    UIWindow* window = host.window;
    if (!playerLayer.superlayer || !window) {
        return NO;
    }
    CGRect video = playerLayer.videoRect;
    if (CGRectIsEmpty(video)) {
        return NO;
    }
    video = NXUnzoomed(video, playerLayer, host.layer);
    CGRect placed = [host.layer convertRect:video toLayer:window.layer];
    CGSize screen = window.bounds.size;
    UIEdgeInsets safe = window.safeAreaInsets;
    double aspect = placed.size.width / placed.size.height;
    double safeW = screen.width - safe.left - safe.right, safeH = screen.height - safe.top - safe.bottom;
    NXZoomLevels fitted = nxzoom_levels(aspect, screen.width, screen.height, safeW, safeH, 1);
    if (!fitted.count) {
        return NO;
    }
    double netflix = placed.size.width / fitted.fitW;
    p->levels = nxzoom_levels(aspect, screen.width, screen.height, safeW, safeH, netflix);
    p->video = video;
    p->screen = screen;
    p->netflix = netflix;
    p->offset = CGPointMake(CGRectGetMidX(placed) - screen.width / 2, CGRectGetMidY(placed) - screen.height / 2);
    return p->levels.count > 0;
}

- (CGPoint)clamped:(CGPoint)offset scale:(double)scale picture:(const NXPicture*)p {
    return CGPointMake(nxzoom_offset(offset.x, scale * p->levels.fitW, p->screen.width),
                       nxzoom_offset(offset.y, scale * p->levels.fitH, p->screen.height));
}

// Netflix's own size and place: no transform at all.
- (BOOL)isNetflixs:(const NXPicture*)p {
    return nxzoom_same(_scale, p->netflix) && hypot(_offset.x - p->offset.x, _offset.y - p->offset.y) < 1.5;
}

- (CGPoint)anchor {
    CALayer* root = _host.layer;
    CGRect bounds = root.bounds;
    return CGPointMake(bounds.origin.x + root.anchorPoint.x * bounds.size.width,
                       bounds.origin.y + root.anchorPoint.y * bounds.size.height);
}

- (void)setSublayerTransform:(CGAffineTransform)transform animated:(BOOL)animated {
    CALayer* root = _host.layer;
    if (!root) {
        return;
    }
    CATransform3D to = CATransform3DMakeAffineTransform(transform);
    if (CATransform3DEqualToTransform(root.sublayerTransform, to)) {
        return;
    }
    CALayer* on = root.presentationLayer ?: root;
    CATransform3D from = on.sublayerTransform;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    root.sublayerTransform = to;
    [root removeAnimationForKey:@"nxzoom"];
    if (animated) {
        CABasicAnimation* move = [CABasicAnimation animationWithKeyPath:@"sublayerTransform"];
        move.fromValue = [NSValue valueWithCATransform3D:from];
        move.duration = kSettle;
        move.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [root addAnimation:move forKey:@"nxzoom"];
    }
    [CATransaction commit];
}

- (void)removeTransform {
    if (_applied) {
        _applied = NO;
        _transform = CGAffineTransformIdentity;
        [self setSublayerTransform:CGAffineTransformIdentity animated:NO];
    }
}

// Puts the zoom (_scale, _offset) on the layer.
- (void)apply:(const NXPicture*)p animated:(BOOL)animated {
    if (!_zoomed) {
        if (_applied) {
            _applied = NO;
            _transform = CGAffineTransformIdentity;
            [self setSublayerTransform:CGAffineTransformIdentity animated:animated];
        }
        return;
    }
    UIWindow* window = _host.window;
    CGPoint middle = [_host.layer convertPoint:CGPointMake(p->screen.width / 2, p->screen.height / 2) fromLayer:window.layer];
    CGPoint anchor = [self anchor];
    double k = _scale / p->netflix;
    // A sublayer point q shows at anchor + k (q - anchor) + t: the picture's middle
    // is to land at the screen's middle plus the offset.
    double tx = middle.x + _offset.x - anchor.x - k * (CGRectGetMidX(p->video) - anchor.x);
    double ty = middle.y + _offset.y - anchor.y - k * (CGRectGetMidY(p->video) - anchor.y);
    _transform = CGAffineTransformMake(k, 0, 0, k, tx, ty);
    _applied = YES;
    [self setSublayerTransform:_transform animated:animated];
}

- (void)forget {
    _zoomed = NO;
    _level = NXLevelNone;
    _offset = CGPointZero;
}

- (void)refresh {
    if (!_zoomed || _pinching || _dragging) {
        return;
    }
    NXPicture p;
    if (![self measure:&p]) {
        return;  // between pictures: leave things as they are
    }
    if (!isnan(_netflix) && fabs(log(p.netflix / _netflix)) > kNetflixChanged) {
        if (++_changed < 4) {
            return;
        }
        NXLog(@"zoom: Netflix resized its picture (%.3f -> %.3f of fit); zoom dropped", _netflix, p.netflix);
        [self forget];
        [self apply:&p animated:NO];
        return;
    }
    _changed = 0;
    _netflix = p.netflix;
    if (_level != NXLevelNone) {
        // A level held stays that level for a picture of another shape.
        int i = nxzoom_find(&p.levels, _level);
        if (i >= 0) {
            _scale = p.levels.scale[i];
        }
    }
    _scale = nxzoom_clamp(&p.levels, _scale);
    _offset = [self clamped:_offset scale:_scale picture:&p];
    if ([self isNetflixs:&p]) {
        // (e.g. the next episode's picture already fills the screen)
        [self removeTransform];
        return;
    }
    [self apply:&p animated:NO];
}

- (BOOL)beginPinch:(CGPoint)finger {
    NXPicture p;
    if (![self measure:&p]) {
        return NO;
    }
    _netflix = p.netflix;
    _changed = 0;
    _startScale = _applied ? _scale : p.netflix;
    _startOffset = _applied ? _offset : p.offset;
    _startFinger = CGPointMake(finger.x - p.screen.width / 2, finger.y - p.screen.height / 2);
    _scale = _startScale;
    _offset = _startOffset;
    _zoomed = YES;
    _level = NXLevelNone;
    _pinching = YES;
    _dragging = NO;
    _reach = nxzoom_snap(&p.levels, _scale);
    _reachKind = _reach >= 0 ? p.levels.kind[_reach] : NXLevelNone;
    if (_logs < 3) {
        UIView* host = _host;
        BOOL clips = NO;
        for (UIView* v = host; v && v != host.window; v = v.superview) {
            clips = clips || ((v.clipsToBounds || v.layer.masksToBounds) && v.bounds.size.width < p.screen.width - 1);
        }
        NXLog(@"zoom: screen %@, safe area %@, player view %@%@, picture %@ (%.3f of fit); levels fit %.0fx%.0f, fill %.3f, range %.3f-%.3f",
              NSStringFromCGSize(p.screen), NSStringFromUIEdgeInsets(host.window.safeAreaInsets),
              NSStringFromCGRect(host.frame), clips ? @", CLIPPED by a smaller view" : @"", NSStringFromCGRect(p.video),
              p.netflix, p.levels.fitW, p.levels.fitH, p.levels.fill, p.levels.min, p.levels.max);
    }
    return YES;
}

- (void)pinch:(double)factor at:(CGPoint)finger {
    NXPicture p;
    if (!_pinching || ![self measure:&p]) {
        return;
    }
    _scale = nxzoom_stretch(&p.levels, _startScale * factor);
    double ratio = _scale / _startScale;
    CGPoint f = CGPointMake(finger.x - p.screen.width / 2, finger.y - p.screen.height / 2);
    CGPoint follow = CGPointMake(nxzoom_follow(f.x, _startFinger.x, _startOffset.x, ratio),
                                 nxzoom_follow(f.y, _startFinger.y, _startOffset.y, ratio));
    _offset = [self clamped:follow scale:_scale picture:&p];
    _reach = nxzoom_snap(&p.levels, _scale);
    _reachKind = _reach >= 0 ? p.levels.kind[_reach] : NXLevelNone;
    [self apply:&p animated:NO];
}

- (void)endPinch {
    if (!_pinching) {
        return;
    }
    _pinching = NO;
    NXPicture p;
    if (![self measure:&p]) {
        return;
    }
    double was = _scale;
    int i = nxzoom_snap(&p.levels, _scale);
    _scale = i >= 0 ? p.levels.scale[i] : nxzoom_clamp(&p.levels, _scale);
    _level = i >= 0 ? p.levels.kind[i] : NXLevelNone;
    _reach = i;
    _reachKind = _level;
    _offset = [self clamped:CGPointMake(_offset.x * _scale / was, _offset.y * _scale / was) scale:_scale picture:&p];
    if (nxzoom_same(_scale, p.netflix)) {
        _offset = p.offset;
        _zoomed = NO;
        _level = NXLevelNone;
    }
    [self apply:&p animated:YES];
    if (_logs++ < 12) {
        NXLog(@"zoom: left at %@ (%.3f of fit)%@", self.title, _scale, _zoomed ? @"" : @", Netflix's own");
    }
}

- (BOOL)canDrag {
    NXPicture p;
    if (![self measure:&p]) {
        return NO;
    }
    double scale = _applied ? _scale : p.netflix;
    return scale * p.levels.fitW > p.screen.width + 1 || scale * p.levels.fitH > p.screen.height + 1;
}

- (void)beginDrag {
    NXPicture p;
    if (_pinching || ![self measure:&p]) {
        return;
    }
    _netflix = p.netflix;
    _changed = 0;
    if (!_applied) {
        _scale = p.netflix;
        _offset = p.offset;
        _level = NXLevelNone;
    }
    _startOffset = _offset;
    _zoomed = YES;
    _dragging = YES;
}

- (void)drag:(CGPoint)translation {
    NXPicture p;
    if (!_dragging || ![self measure:&p]) {
        return;
    }
    _offset = [self clamped:CGPointMake(_startOffset.x + translation.x, _startOffset.y + translation.y) scale:_scale picture:&p];
    [self apply:&p animated:NO];
}

- (void)endDrag {
    if (!_dragging) {
        return;
    }
    _dragging = NO;
    NXPicture p;
    if ([self measure:&p] && [self isNetflixs:&p]) {
        [self forget];
        [self apply:&p animated:NO];
    }
}

- (CGRect)shown:(CGRect)video {
    if (!_applied) {
        return video;
    }
    CGPoint a = [self anchor];
    CGRect moved = CGRectApplyAffineTransform(CGRectOffset(video, -a.x, -a.y), _transform);
    return CGRectOffset(moved, a.x, a.y);
}

- (CGRect)screen {
    UIView* host = _host;
    UIWindow* window = host.window;
    return window ? [host.layer convertRect:window.layer.bounds fromLayer:window.layer] : CGRectNull;
}

- (CGRect)sublayerFrameFor:(CGRect)shown {
    if (!_applied) {
        return shown;
    }
    CGPoint a = [self anchor];
    CGRect moved = CGRectApplyAffineTransform(CGRectOffset(shown, -a.x, -a.y), CGAffineTransformInvert(_transform));
    return CGRectOffset(moved, a.x, a.y);
}

@end
