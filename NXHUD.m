#import "NXHUD.h"
#import "NXMenu.h"

NSString* NXTime(double seconds) {
    if (!isfinite(seconds) || seconds < 0) {
        seconds = 0;
    }
    long s = (long)llround(seconds);
    if (s >= 3600) {
        return [NSString stringWithFormat:@"%ld:%02ld:%02ld", s / 3600, (s / 60) % 60, s % 60];
    }
    return [NSString stringWithFormat:@"%ld:%02ld", s / 60, s % 60];
}

static UILabel* NXLabel(CGFloat size, UIFontWeight weight) {
    UILabel* label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont monospacedDigitSystemFontOfSize:size weight:weight];
    return label;
}

@implementation NXHUD {
    UILabel* _title;
    UIImageView* _icon;
    UIView* _track;
    UIView* _fill;
    NSLayoutConstraint* _fillWidth;
    UILabel* _left;
    UILabel* _right;
    UIStackView* _row;
    NSTimer* _timer;
}

- (instancetype)init {
    UIVisualEffect* glass = NXGlassEffect();  // the same glass as the Fansub menu
    self = [super initWithEffect:glass];
    if (!self) {
        return nil;
    }
    if (!glass) {
        self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.78];
    }
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.layer.cornerRadius = 18;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.clipsToBounds = YES;
    self.alpha = 0;
    self.userInteractionEnabled = NO;

    _title = NXLabel(18, UIFontWeightBold);
    _icon = [UIImageView new];
    _icon.translatesAutoresizingMaskIntoConstraints = NO;
    _icon.tintColor = UIColor.whiteColor;
    _icon.contentMode = UIViewContentModeScaleAspectFit;
    UIStackView* top = [[UIStackView alloc] initWithArrangedSubviews:@[ _icon, _title ]];
    top.spacing = 6;
    top.alignment = UIStackViewAlignmentCenter;

    _track = [UIView new];
    _track.translatesAutoresizingMaskIntoConstraints = NO;
    _track.backgroundColor = [UIColor colorWithWhite:1 alpha:0.25];
    _track.layer.cornerRadius = 1.5;
    _fill = [UIView new];
    _fill.translatesAutoresizingMaskIntoConstraints = NO;
    _fill.backgroundColor = UIColor.whiteColor;
    _fill.layer.cornerRadius = 1.5;
    [_track addSubview:_fill];

    _left = NXLabel(13, UIFontWeightMedium);
    _right = NXLabel(13, UIFontWeightMedium);
    _right.textColor = [UIColor colorWithWhite:1 alpha:0.5];
    _row = [[UIStackView alloc] initWithArrangedSubviews:@[ _left, [UIView new], _right ]];
    _row.spacing = 12;

    UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[ top, _track, _row ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;
    [self.contentView addSubview:stack];

    _fillWidth = [_fill.widthAnchor constraintEqualToConstant:0];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
        [stack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
        [stack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
        [stack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10],
        [self.widthAnchor constraintGreaterThanOrEqualToConstant:120],
        [_icon.widthAnchor constraintEqualToConstant:20],
        [_icon.heightAnchor constraintEqualToConstant:20],
        [_track.heightAnchor constraintEqualToConstant:3],
        [_fill.leadingAnchor constraintEqualToAnchor:_track.leadingAnchor],
        [_fill.topAnchor constraintEqualToAnchor:_track.topAnchor],
        [_fill.bottomAnchor constraintEqualToAnchor:_track.bottomAnchor],
        _fillWidth,
    ]];
    return self;
}

- (void)showTitle:(NSString*)title
            image:(NSString*)symbol
         fraction:(double)fraction
             left:(NSString*)left
            right:(NSString*)right
             hold:(BOOL)hold {
    _title.text = title;
    UIImageSymbolConfiguration* config =
        [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
    _icon.image = symbol ? [UIImage systemImageNamed:symbol withConfiguration:config] : nil;
    _icon.hidden = symbol == nil;
    _track.hidden = fraction < 0;
    _row.hidden = left == nil && right == nil;
    _left.text = left;
    _right.text = right;
    [self.superview bringSubviewToFront:self];
    [self layoutIfNeeded];
    _fillWidth.constant = _track.bounds.size.width * MAX(0, MIN(1, fraction));
    [_timer invalidate];
    _timer = nil;
    self.alpha = 1;
    if (!hold) {
        [self hideSoon];
    }
}

- (void)hideSoon {
    [_timer invalidate];
    __weak typeof(self) weakSelf = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.9
                                             repeats:NO
                                               block:^(NSTimer* timer) {
                                                   [UIView animateWithDuration:0.25
                                                                    animations:^{
                                                                        weakSelf.alpha = 0;
                                                                    }];
                                               }];
}

@end
