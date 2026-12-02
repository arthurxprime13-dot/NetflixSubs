#import "NXPanel.h"

static UIFont* NXRowFont(BOOL selected) {
    return [UIFont systemFontOfSize:20 weight:selected ? UIFontWeightBold : UIFontWeightMedium];
}

// A list row like Netflix's: a checkmark column, then the title.
@interface NXRow : UIButton
@property (nonatomic, readonly) UILabel* title;
@property (nonatomic, readonly) UIImageView* icon;
@property (nonatomic) BOOL checked;
- (instancetype)initWithTitle:(NSString*)title symbol:(NSString*)symbol;
@end

@implementation NXRow
- (instancetype)initWithTitle:(NSString*)title symbol:(NSString*)symbol {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        _icon = [UIImageView new];
        _icon.translatesAutoresizingMaskIntoConstraints = NO;
        _icon.tintColor = UIColor.whiteColor;
        _icon.contentMode = UIViewContentModeCenter;
        _icon.image = symbol ? [UIImage systemImageNamed:symbol
                                       withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:19
                                                                                                         weight:UIImageSymbolWeightSemibold]]
                             : nil;
        _title = [UILabel new];
        _title.translatesAutoresizingMaskIntoConstraints = NO;
        _title.text = title;
        _title.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [self addSubview:_icon];
        [self addSubview:_title];
        [NSLayoutConstraint activateConstraints:@[
            [self.heightAnchor constraintEqualToConstant:44],
            [_icon.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_icon.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_icon.widthAnchor constraintEqualToConstant:30],
            [_title.leadingAnchor constraintEqualToAnchor:_icon.trailingAnchor constant:14],
            [_title.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor],
            [_title.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        ]];
        self.checked = NO;
    }
    return self;
}
- (void)setChecked:(BOOL)checked {
    _checked = checked;
    _title.font = NXRowFont(checked);
    _title.textColor = checked ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.6];
}
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.5 : 1;
}
@end

static UIButton* NXSmallButton(NSString* title, id target, SEL action) {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithWhite:1 alpha:0.6] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    [b addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

@implementation NXPanel {
    NXRow* _off;
    NXRow* _track;
    NXRow* _import;
    NXRow* _folder;
    UIButton* _stopFolder;
    UIStackView* _delayRow;
    UILabel* _delayValue;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) {
        return nil;
    }
    UILabel* header = [UILabel new];
    header.text = @"Fansub Subtitles";
    header.textColor = UIColor.whiteColor;
    header.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    UITapGestureRecognizer* log = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(shareLog)];
    log.numberOfTapsRequired = 3;  // triple-tap the heading: share the debug log
    header.userInteractionEnabled = YES;
    [header addGestureRecognizer:log];

    _off = [[NXRow alloc] initWithTitle:@"Off" symbol:nil];
    [_off addTarget:self action:@selector(selectOff) forControlEvents:UIControlEventTouchUpInside];
    _track = [[NXRow alloc] initWithTitle:@"" symbol:nil];
    [_track addTarget:self action:@selector(selectTrack) forControlEvents:UIControlEventTouchUpInside];
    _import = [[NXRow alloc] initWithTitle:@"Import Subtitles" symbol:@"square.and.arrow.down"];
    [_import addTarget:self action:@selector(import) forControlEvents:UIControlEventTouchUpInside];
    _folder = [[NXRow alloc] initWithTitle:@"" symbol:@"folder"];
    [_folder addTarget:self action:@selector(folder) forControlEvents:UIControlEventTouchUpInside];
    _stopFolder = NXSmallButton(@"Stop", self, @selector(forgetFolder));
    UIStackView* folderRow = [[UIStackView alloc] initWithArrangedSubviews:@[ _folder, _stopFolder ]];
    folderRow.spacing = 16;
    folderRow.alignment = UIStackViewAlignmentCenter;

    UILabel* delayTitle = [UILabel new];
    delayTitle.text = @"Delay";
    delayTitle.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    delayTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    _delayValue = [UILabel new];
    _delayValue.textColor = UIColor.whiteColor;
    _delayValue.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightSemibold];
    _delayValue.userInteractionEnabled = YES;
    [_delayValue addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(resetDelay)]];
    UIView* indent = [UIView new];
    [indent.widthAnchor constraintEqualToConstant:30].active = YES;
    _delayRow = [[UIStackView alloc] initWithArrangedSubviews:@[
        indent, delayTitle, NXSmallButton(@"−0.5", self, @selector(earlier)), _delayValue,
        NXSmallButton(@"+0.5", self, @selector(later))
    ]];
    _delayRow.spacing = 14;
    _delayRow.alignment = UIStackViewAlignmentCenter;
    [_delayRow setCustomSpacing:14 afterView:indent];

    UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[ header, _off, _track, _import, folderRow, _delayRow ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentLeading;
    stack.spacing = 2;
    [stack setCustomSpacing:12 afterView:header];
    [self addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_track.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor],
        [_folder.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor constant:-80],
    ]];
    [self refresh];
    return self;
}

- (void)refresh {
    BOOL has = self.trackName != nil;
    BOOL on = has && self.trackOn;
    UIImageSymbolConfiguration* check = [UIImageSymbolConfiguration configurationWithPointSize:20
                                                                                        weight:UIImageSymbolWeightBold];
    UIImage* mark = [UIImage systemImageNamed:@"checkmark" withConfiguration:check];
    _off.checked = !on;
    _off.icon.image = on ? nil : mark;
    _track.hidden = !has;
    _track.title.text = self.trackName.stringByDeletingPathExtension;
    _track.checked = on;
    _track.icon.image = on ? mark : nil;
    _folder.title.text = self.folderName ? [NSString stringWithFormat:@"Folder: %@", self.folderName] : @"Choose Folder";
    _stopFolder.hidden = self.folderName == nil;
    _delayValue.text = [NSString stringWithFormat:@"%+.1f s", self.delay];
    _delayRow.hidden = !on;
}

- (void)selectOff {
    [self.actions panelSelectOff];
}
- (void)selectTrack {
    [self.actions panelSelectTrack];
}
- (void)import {
    [self.actions panelImport];
}
- (void)folder {
    [self.actions panelChooseFolder];
}
- (void)forgetFolder {
    [self.actions panelForgetFolder];
}
- (void)earlier {
    [self.actions panelNudgeDelay:-0.5];
}
- (void)later {
    [self.actions panelNudgeDelay:0.5];
}
- (void)resetDelay {
    [self.actions panelNudgeDelay:NAN];
}
- (void)shareLog {
    [self.actions panelShareLog];
}

@end
