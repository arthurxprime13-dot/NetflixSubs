#import "NXMenu.h"
#import <objc/message.h>

// Liquid Glass (iOS 26's UIGlassEffect) in its clear style: the most see-through
// one, with little blur and no colour boost, darkened just enough for white text.
// Looked up at run time because the build SDK predates it. nil before iOS 26.
UIVisualEffect* NXGlassEffect(void) {
    Class glass = NSClassFromString(@"UIGlassEffect");
    SEL make = NSSelectorFromString(@"effectWithStyle:");
    if (!glass || ![glass respondsToSelector:make]) {
        return nil;
    }
    UIVisualEffect* effect = ((id (*)(id, SEL, NSInteger))objc_msgSend)(glass, make, 1);  // .clear
    SEL tint = NSSelectorFromString(@"setTintColor:");
    if ([effect respondsToSelector:tint]) {
        ((void (*)(id, SEL, id))objc_msgSend)(effect, tint, [UIColor colorWithWhite:0 alpha:0.42]);
    }
    return effect;
}

static UIImage* NXSymbol(NSString* name, CGFloat size, UIImageSymbolWeight weight) {
    return [UIImage systemImageNamed:name
                   withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:size weight:weight]];
}

static UIColor* NXSecondary(void) {
    return [UIColor colorWithWhite:1 alpha:0.55];
}

// One menu row: icon, title over an optional detail line, and a trailing control.
// Tapping anywhere outside the trailing control runs the row's action.
@interface NXMenuRow : UIControl
@property (nonatomic, readonly) UILabel* title;
@property (nonatomic, readonly) UILabel* detail;
@property (nonatomic, readonly) UIImageView* icon;
- (instancetype)initWithSymbol:(NSString*)symbol title:(NSString*)title accessory:(UIView*)accessory;
@end

@implementation NXMenuRow {
    __weak UIView* _accessory;
}
// The row takes the touch itself unless it lands on its trailing control (switch,
// buttons); otherwise the layout views inside would receive it and the row would
// only see it second-hand, which loses taps.
- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    UIView* hit = [super hitTest:point withEvent:event];
    if (!hit) {
        return nil;
    }
    UIView* accessory = _accessory;
    if (self.enabled && accessory && [hit isDescendantOfView:accessory] && hit.userInteractionEnabled) {
        return hit;
    }
    return self;
}
- (instancetype)initWithSymbol:(NSString*)symbol title:(NSString*)title accessory:(UIView*)accessory {
    self = [super initWithFrame:CGRectZero];
    if (!self) {
        return nil;
    }
    self.translatesAutoresizingMaskIntoConstraints = NO;
    _icon = [[UIImageView alloc] initWithImage:NXSymbol(symbol, 19, UIImageSymbolWeightRegular)];
    _icon.tintColor = UIColor.whiteColor;
    _icon.contentMode = UIViewContentModeCenter;
    _icon.translatesAutoresizingMaskIntoConstraints = NO;

    _title = [UILabel new];
    _title.text = title;
    _title.textColor = UIColor.whiteColor;
    _title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _detail = [UILabel new];
    _detail.textColor = NXSecondary();
    _detail.font = [UIFont systemFontOfSize:11.5];
    _detail.lineBreakMode = NSLineBreakByTruncatingMiddle;
    _detail.hidden = YES;
    UIStackView* text = [[UIStackView alloc] initWithArrangedSubviews:@[ _title, _detail ]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 2;
    text.userInteractionEnabled = NO;

    NSMutableArray* parts = [NSMutableArray arrayWithObjects:_icon, text, nil];
    _accessory = accessory;
    if (accessory) {
        [accessory setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [accessory setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [parts addObject:accessory];
    }
    UIStackView* row = [[UIStackView alloc] initWithArrangedSubviews:parts];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:self.topAnchor constant:4],
        [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-4],
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:44],
        [_icon.widthAnchor constraintEqualToConstant:26],
    ]];
    return self;
}
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.55 : 1;
}
- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    self.alpha = enabled ? 1 : 0.4;
}
@end

@implementation NXMenu {
    NSTimer* _repeat;             // a held − / + button repeating
    double _repeatStep;
    CFTimeInterval _repeatStarted;
    BOOL _repeatFast;
    UIVisualEffectView* _glass;
    UIScrollView* _scroll;
    UIStackView* _stack;
    NXMenuRow* _track;
    UISwitch* _trackSwitch;
    NXMenuRow* _folder;
    UIButton* _folderAccessory;  // a chevron, or "Stop" while a folder is set
    BOOL _confirmingStop;        // "Stop" was tapped once: it now reads "Remove?"
    NXMenuRow* _delayRow;
    NXMenuRow* _matchRow;
    NXMenuRow* _alignRow;
    UIButton* _matchAccessory;
    UISwitch* _statsSwitch;
    UISwitch* _qualitySwitch;
    UISwitch* _diagnosticsSwitch;
    UILabel* _delayValue;
    BOOL _collapsed;             // drawn into its button, for opening and closing
    CGRect _source;
}

static const CGFloat kPadding = 20;
static const CGFloat kCorner = 30;
static const CGFloat kTop = 13, kBottom = 8;  // above the first row and below the last
static const double kFrame = 1001.0 / 24000;  // one frame of 23.976 fps video

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) {
        return nil;
    }
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.25;
    self.layer.shadowRadius = 22;
    self.layer.shadowOffset = CGSizeMake(0, 8);

    UIVisualEffect* glass = NXGlassEffect();
    _glass = [[UIVisualEffectView alloc] initWithEffect:glass];
    if (!glass) {
        _glass.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.78];  // no blur: no colour boost
    }
    _glass.frame = self.bounds;
    _glass.layer.cornerRadius = kCorner;
    _glass.layer.cornerCurve = kCACornerCurveContinuous;
    _glass.clipsToBounds = YES;
    [self addSubview:_glass];

    _scroll = [[UIScrollView alloc] initWithFrame:self.bounds];
    _scroll.showsVerticalScrollIndicator = NO;
    _scroll.alwaysBounceVertical = NO;
    _scroll.delaysContentTouches = NO;  // rows react at once
    _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [_glass.contentView addSubview:_scroll];

    _stack = [UIStackView new];
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.spacing = 0;
    [_scroll addSubview:_stack];
    [NSLayoutConstraint activateConstraints:@[
        [_stack.leadingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.leadingAnchor constant:kPadding],
        [_stack.trailingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.trailingAnchor constant:-kPadding],
        [_stack.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor constant:kTop],
        [_stack.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-kBottom],
        [_stack.widthAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.widthAnchor constant:-2 * kPadding],
    ]];

    // Subtitles
    [self addSection:@"Subtitles"];
    _trackSwitch = [UISwitch new];
    _trackSwitch.onTintColor = UIColor.systemBlueColor;
    [_trackSwitch addTarget:self action:@selector(trackSwitched) forControlEvents:UIControlEventValueChanged];
    _track = [[NXMenuRow alloc] initWithSymbol:@"captions.bubble" title:@"Fansub Track" accessory:_trackSwitch];
    [_track addTarget:self action:@selector(trackRowTapped) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:_track];

    NXMenuRow* import = [[NXMenuRow alloc] initWithSymbol:@"square.and.arrow.down"
                                                    title:@"Import Subtitles"
                                                accessory:[self chevron]];
    import.detail.text = @".ass, .srt or .vtt, with fonts";
    import.detail.hidden = NO;
    [import addTarget:self action:@selector(import) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:import];

    _folderAccessory = [UIButton buttonWithType:UIButtonTypeSystem];
    _folderAccessory.tintColor = NXSecondary();
    [_folderAccessory setTitleColor:NXSecondary() forState:UIControlStateNormal];
    _folderAccessory.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [_folderAccessory addTarget:self action:@selector(folderAccessoryTapped) forControlEvents:UIControlEventTouchUpInside];
    _folder = [[NXMenuRow alloc] initWithSymbol:@"folder" title:@"Episode Folder" accessory:_folderAccessory];
    _folder.detail.hidden = NO;
    [_folder addTarget:self action:@selector(folder) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:_folder];

    // Timing
    [self addSection:@"Timing"];
    _delayValue = [UILabel new];
    _delayValue.textColor = UIColor.whiteColor;
    _delayValue.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
    _delayValue.textAlignment = NSTextAlignmentCenter;
    _delayValue.userInteractionEnabled = YES;
    [_delayValue addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(resetDelay)]];
    [_delayValue.widthAnchor constraintGreaterThanOrEqualToConstant:62].active = YES;
    UIStackView* stepper = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self stepButton:@"minus" step:-1], _delayValue, [self stepButton:@"plus" step:1]
    ]];
    stepper.alignment = UIStackViewAlignmentCenter;
    stepper.spacing = 5;
    _delayRow = [[NXMenuRow alloc] initWithSymbol:@"timer" title:@"Delay" accessory:stepper];
    _delayRow.detail.text = @"Tap to reset · hold − / + to repeat";
    _delayRow.detail.hidden = NO;
    [_stack addArrangedSubview:_delayRow];

    _matchAccessory = [UIButton buttonWithType:UIButtonTypeSystem];
    _matchAccessory.tintColor = NXSecondary();
    [_matchAccessory setTitleColor:NXSecondary() forState:UIControlStateNormal];
    _matchAccessory.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _matchAccessory.userInteractionEnabled = NO;  // the whole row is the button
    _matchRow = [[NXMenuRow alloc] initWithSymbol:@"waveform" title:@"Match Netflix Timing" accessory:_matchAccessory];
    _matchRow.detail.hidden = NO;
    [_matchRow addTarget:self action:@selector(matchTiming) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:_matchRow];

    UIStackView* frames = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self frameButton:@"backward.frame" fallback:@"chevron.left" count:-1],
        [self frameButton:@"forward.frame" fallback:@"chevron.right" count:1]
    ]];
    frames.spacing = 6;
    _alignRow = [[NXMenuRow alloc] initWithSymbol:@"scope" title:@"Align to This Frame" accessory:frames];
    _alignRow.detail.text = @"Pause where a sign appears, then tap";
    _alignRow.detail.hidden = NO;
    [_alignRow addTarget:self action:@selector(alignToFrame) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:_alignRow];

    // Video
    [self addSection:@"Video"];
    _qualitySwitch = [UISwitch new];
    _qualitySwitch.onTintColor = UIColor.systemBlueColor;
    [_qualitySwitch addTarget:self action:@selector(qualitySwitched) forControlEvents:UIControlEventValueChanged];
    NXMenuRow* quality = [[NXMenuRow alloc] initWithSymbol:@"sparkles.tv" title:@"Full Quality" accessory:_qualitySwitch];
    quality.detail.text = @"Allow held-back streams · reopen Netflix";
    quality.detail.hidden = NO;
    [quality addTarget:self action:@selector(qualityRowTapped) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:quality];

    // Help
    [self addSection:@"Help"];
    _statsSwitch = [UISwitch new];
    _statsSwitch.onTintColor = UIColor.systemBlueColor;
    [_statsSwitch addTarget:self action:@selector(statsSwitched) forControlEvents:UIControlEventValueChanged];
    NXMenuRow* stats = [[NXMenuRow alloc] initWithSymbol:@"chart.bar.xaxis" title:@"Stats" accessory:_statsSwitch];
    stats.detail.text = @"Netflix stream and fansub timing";
    stats.detail.hidden = NO;
    [stats addTarget:self action:@selector(statsRowTapped) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:stats];

    _diagnosticsSwitch = [UISwitch new];
    _diagnosticsSwitch.onTintColor = UIColor.systemBlueColor;
    [_diagnosticsSwitch addTarget:self action:@selector(diagnosticsSwitched) forControlEvents:UIControlEventValueChanged];
    NXMenuRow* diagnostics = [[NXMenuRow alloc] initWithSymbol:@"waveform" title:@"Stream Diagnostics" accessory:_diagnosticsSwitch];
    diagnostics.detail.text = @"Timing and variants · reopen Netflix";
    diagnostics.detail.hidden = NO;
    [diagnostics addTarget:self action:@selector(diagnosticsRowTapped) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:diagnostics];

    NXMenuRow* log = [[NXMenuRow alloc] initWithSymbol:@"doc.text" title:@"Share Debug Log" accessory:[self chevron]];
    [log addTarget:self action:@selector(shareLog) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:log];

    [self refresh];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self shape];
}

// The glass covers the menu, or just its button while collapsed. The rows keep their
// full size and place either way, so nothing reflows while the glass moves over them.
- (void)shape {
    CGRect glass = _collapsed ? _source : self.bounds;
    _glass.frame = glass;
    _glass.layer.cornerRadius = _collapsed ? MIN(glass.size.width, glass.size.height) / 2 : kCorner;
    _scroll.frame = CGRectMake(-glass.origin.x, -glass.origin.y, self.bounds.size.width, self.bounds.size.height);
    _scroll.alpha = _collapsed ? 0 : 1;
}

- (void)collapseInto:(CGRect)source {
    _collapsed = YES;
    _source = source;
    [self shape];
    [_glass layoutIfNeeded];
}

- (void)expand {
    _collapsed = NO;
    [self shape];
    [_glass layoutIfNeeded];
}

// A section heading followed by a thin rule to the right edge.
- (void)addSection:(NSString*)name {
    UILabel* label = [UILabel new];
    label.text = name;
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    [label setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIView* rule = [UIView new];
    rule.backgroundColor = [UIColor colorWithWhite:1 alpha:0.18];
    [rule.heightAnchor constraintEqualToConstant:1].active = YES;
    UIStackView* header = [[UIStackView alloc] initWithArrangedSubviews:@[ label, rule ]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 12;
    if (_stack.arrangedSubviews.count) {
        [_stack setCustomSpacing:10 afterView:_stack.arrangedSubviews.lastObject];
    }
    [_stack addArrangedSubview:header];
    [_stack setCustomSpacing:2 afterView:header];
}

- (UIImageView*)chevron {
    UIImageView* v = [[UIImageView alloc] initWithImage:NXSymbol(@"chevron.right", 12.5, UIImageSymbolWeightSemibold)];
    v.tintColor = NXSecondary();
    v.contentMode = UIViewContentModeCenter;
    return v;
}

- (UIButton*)stepButton:(NSString*)symbol step:(double)step {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setImage:NXSymbol(symbol, 15, UIImageSymbolWeightMedium) forState:UIControlStateNormal];
    b.tintColor = UIColor.whiteColor;
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
    b.layer.cornerRadius = 17.5;
    [NSLayoutConstraint activateConstraints:@[
        [b.widthAnchor constraintEqualToConstant:35],
        [b.heightAnchor constraintEqualToConstant:35],
    ]];
    b.tag = step > 0 ? 1 : -1;
    [b addTarget:self action:@selector(startRepeat:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(stopRepeat)
        forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return b;
}

- (CGSize)sizeForWidth:(CGFloat)width maxHeight:(CGFloat)maxHeight {
    CGSize fit = [_stack systemLayoutSizeFittingSize:CGSizeMake(width - 2 * kPadding, UILayoutFittingCompressedSize.height)
                       withHorizontalFittingPriority:UILayoutPriorityRequired
                             verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGFloat height = fit.height + kTop + kBottom;
    _scroll.alwaysBounceVertical = height > maxHeight;
    return CGSizeMake(width, MIN(height, maxHeight));
}

- (void)refresh {
    BOOL has = self.trackName != nil;
    _trackSwitch.on = has && self.trackOn;
    _trackSwitch.enabled = has;
    _track.detail.text = has ? self.trackName.stringByDeletingPathExtension
                             : (self.showName ? [NSString stringWithFormat:@"No file for %@", self.showName] : @"No file loaded");
    _track.detail.hidden = NO;
    if (self.folderName) {
        _folder.detail.text = self.showName ? [NSString stringWithFormat:@"%@ · for %@", self.folderName, self.showName]
                                            : self.folderName;
    } else {
        _folder.detail.text = self.showName ? [NSString stringWithFormat:@"None for %@", self.showName]
                                            : @"Loads each episode's file by itself";
    }
    if (!self.folderName) {
        _confirmingStop = NO;
    }
    if (self.folderName) {
        [_folderAccessory setImage:nil forState:UIControlStateNormal];
        [_folderAccessory setTitle:_confirmingStop ? @"Remove?" : @"Stop" forState:UIControlStateNormal];
        [_folderAccessory setTitleColor:_confirmingStop ? UIColor.systemRedColor : NXSecondary() forState:UIControlStateNormal];
    } else {
        [_folderAccessory setTitle:nil forState:UIControlStateNormal];
        [_folderAccessory setImage:NXSymbol(@"chevron.right", 12.5, UIImageSymbolWeightSemibold) forState:UIControlStateNormal];
    }
    _delayValue.text = [NSString stringWithFormat:@"%+.2f s", self.delay];
    _alignRow.enabled = has;
    _delayRow.enabled = has && self.trackOn;
    _matchRow.enabled = has;
    _matchRow.detail.text = self.matchStatus ?: @"Plays 1–2 min against Netflix's subtitles";
    if (self.matching) {
        [_matchAccessory setImage:nil forState:UIControlStateNormal];
        [_matchAccessory setTitle:@"Stop" forState:UIControlStateNormal];
    } else {
        [_matchAccessory setTitle:nil forState:UIControlStateNormal];
        [_matchAccessory setImage:NXSymbol(@"chevron.right", 12.5, UIImageSymbolWeightSemibold) forState:UIControlStateNormal];
    }
    _statsSwitch.on = self.statsOn;
    _qualitySwitch.on = self.fullQualityOn;
    _diagnosticsSwitch.on = self.streamDiagnosticsOn;
}

#pragma mark - Actions

- (void)trackSwitched {
    if (_trackSwitch.on) {
        [self.actions panelSelectTrack];
    } else {
        [self.actions panelSelectOff];
    }
}
- (void)trackRowTapped {
    if (!self.trackName) {
        [self import];
        return;
    }
    [_trackSwitch setOn:!_trackSwitch.on animated:YES];
    [self trackSwitched];
}
- (void)import {
    [self.actions panelClose];
    [self.actions panelImport];
}
- (void)folder {
    [self.actions panelClose];
    [self.actions panelChooseFolder];
}
// Removing the folder takes two taps: "Stop", then "Remove?" within 3 seconds.
- (void)folderAccessoryTapped {
    if (!self.folderName) {
        [self folder];
        return;
    }
    if (_confirmingStop) {
        _confirmingStop = NO;
        [self.actions panelForgetFolder];
        return;
    }
    _confirmingStop = YES;
    [self refresh];
    __weak NXMenu* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NXMenu* menu = weakSelf;
        if (menu && menu->_confirmingStop) {
            menu->_confirmingStop = NO;
            [menu refresh];
        }
    });
}
// − / +: one 0.1 s step on touch; held, it repeats after 0.4 s every 0.15 s, and
// every 0.05 s once held for 1.5 s.
- (void)startRepeat:(UIButton*)sender {
    [self stopRepeat];
    _repeatStep = sender.tag * kFrame;  // one frame per step
    _repeatStarted = CACurrentMediaTime();
    _repeatFast = NO;
    [self.actions panelNudgeDelay:_repeatStep];
    _repeat = [NSTimer scheduledTimerWithTimeInterval:0.4 target:self selector:@selector(repeatTick) userInfo:nil repeats:NO];
}
- (void)repeatTick {
    if (!self.window || self.window.hidden || !self.trackOn) {
        [self stopRepeat];  // the menu closed or the track went off mid-hold
        return;
    }
    [self.actions panelNudgeDelay:_repeatStep];
    BOOL fast = CACurrentMediaTime() - _repeatStarted >= 1.5;
    if (_repeat.timeInterval == 0 || fast != _repeatFast) {  // 0: the first, one-shot timer
        [_repeat invalidate];
        _repeatFast = fast;
        _repeat = [NSTimer scheduledTimerWithTimeInterval:fast ? 0.05 : 0.15
                                                   target:self
                                                 selector:@selector(repeatTick)
                                                 userInfo:nil
                                                  repeats:YES];
    }
}
- (void)stopRepeat {
    [_repeat invalidate];
    _repeat = nil;
}
- (void)willMoveToWindow:(UIWindow*)window {
    [super willMoveToWindow:window];
    if (!window) {
        [self stopRepeat];
    }
}
- (void)resetDelay {
    [self.actions panelNudgeDelay:NAN];
}
- (UIButton*)frameButton:(NSString*)symbol fallback:(NSString*)fallback count:(NSInteger)count {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImage* image = NXSymbol(symbol, 15, UIImageSymbolWeightMedium) ?: NXSymbol(fallback, 15, UIImageSymbolWeightMedium);
    [b setImage:image forState:UIControlStateNormal];
    b.tintColor = UIColor.whiteColor;
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
    b.layer.cornerRadius = 17.5;
    b.tag = count;
    [NSLayoutConstraint activateConstraints:@[
        [b.widthAnchor constraintEqualToConstant:35],
        [b.heightAnchor constraintEqualToConstant:35],
    ]];
    [b addTarget:self action:@selector(stepFrame:) forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)stepFrame:(UIButton*)sender {
    [self.actions panelStepFrame:sender.tag];
}
- (void)alignToFrame {
    [self.actions panelAlignToFrame];
}
- (void)matchTiming {
    BOOL starting = !self.matching;
    [self.actions panelMatchTiming];
    if (starting) {
        [self.actions panelClose];  // the episode has to play to be heard
    }
}
- (void)statsSwitched {
    [self.actions panelSetStats:_statsSwitch.on];
}
- (void)statsRowTapped {
    [_statsSwitch setOn:!_statsSwitch.on animated:YES];
    [self statsSwitched];
}
- (void)qualitySwitched {
    [self.actions panelSetFullQuality:_qualitySwitch.on];
}
- (void)qualityRowTapped {
    [_qualitySwitch setOn:!_qualitySwitch.on animated:YES];
    [self qualitySwitched];
}
- (void)diagnosticsSwitched {
    [self.actions panelSetStreamDiagnostics:_diagnosticsSwitch.on];
}
- (void)diagnosticsRowTapped {
    [_diagnosticsSwitch setOn:!_diagnosticsSwitch.on animated:YES];
    [self diagnosticsSwitched];
}
- (void)shareLog {
    [self.actions panelClose];
    [self.actions panelShareLog];
}

@end
