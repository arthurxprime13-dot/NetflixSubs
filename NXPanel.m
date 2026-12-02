#import "NXPanel.h"

static UIButton* NXRowButton(NSString* title, id target, SEL action) {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithWhite:1 alpha:0.72] forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateHighlighted];
    b.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    b.titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [b addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:34].active = YES;
    return b;
}

static UIStackView* NXRow(NSArray<UIView*>* views) {
    UIStackView* row = [[UIStackView alloc] initWithArrangedSubviews:views];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 22;
    return row;
}

@implementation NXPanel {
    UILabel* _status;
    UIButton* _load;
    UIButton* _folder;
    UIButton* _forgetFolder;
    UILabel* _delayValue;
    UIStackView* _delayRow;
    UIButton* _netflix;
    UIButton* _off;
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

    _status = [UILabel new];
    _status.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
    _status.textColor = [UIColor colorWithWhite:1 alpha:0.5];
    _status.lineBreakMode = NSLineBreakByTruncatingMiddle;

    _load = NXRowButton(@"Load File…", self, @selector(load));
    _folder = NXRowButton(@"Choose Folder…", self, @selector(folder));
    _forgetFolder = NXRowButton(@"Stop Folder", self, @selector(forgetFolder));

    UILabel* delayTitle = [UILabel new];
    delayTitle.text = @"Delay";
    delayTitle.textColor = [UIColor colorWithWhite:1 alpha:0.72];
    delayTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    UIButton* minus = NXRowButton(@"−0.5", self, @selector(earlier));
    _delayValue = [UILabel new];
    _delayValue.textColor = UIColor.whiteColor;
    _delayValue.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightSemibold];
    UITapGestureRecognizer* reset = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(resetDelay)];
    _delayValue.userInteractionEnabled = YES;
    [_delayValue addGestureRecognizer:reset];
    UIButton* plus = NXRowButton(@"+0.5", self, @selector(later));
    _delayRow = NXRow(@[ delayTitle, minus, _delayValue, plus ]);

    _netflix = NXRowButton(@"", self, @selector(toggleNetflix));
    _off = NXRowButton(@"Turn Off", self, @selector(turnOff));
    UIButton* log = NXRowButton(@"Log", self, @selector(shareLog));
    [log setTitleColor:[UIColor colorWithWhite:1 alpha:0.35] forState:UIControlStateNormal];

    UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        header, _status, NXRow(@[ _load, _folder, _forgetFolder ]), _delayRow, NXRow(@[ _netflix, _off, log ])
    ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentLeading;
    stack.spacing = 6;
    [stack setCustomSpacing:12 afterView:_status];
    [self addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
    [self refresh];
    return self;
}

- (void)refresh {
    BOOL on = self.subtitleName != nil;
    NSMutableArray* status = [NSMutableArray array];
    [status addObject:on ? self.subtitleName.stringByDeletingPathExtension : @"Off"];
    if (self.folderName) {
        [status addObject:[NSString stringWithFormat:@"folder: %@", self.folderName]];
    }
    _status.text = [status componentsJoinedByString:@"  ·  "];
    [_folder setTitle:self.folderName ? @"Change Folder…" : @"Choose Folder…" forState:UIControlStateNormal];
    _forgetFolder.hidden = self.folderName == nil;
    _delayValue.text = [NSString stringWithFormat:@"%+.1f s", self.delay];
    _delayRow.hidden = !on;
    [_netflix setTitle:self.netflixShown ? @"Hide Netflix's" : @"Show Netflix's Too" forState:UIControlStateNormal];
    _netflix.hidden = !on;
    _off.hidden = !on;
}

- (void)load {
    [self.actions panelLoadFile];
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
- (void)toggleNetflix {
    [self.actions panelToggleNetflix];
}
- (void)turnOff {
    [self.actions panelTurnOff];
}
- (void)shareLog {
    [self.actions panelShareLog];
}

@end
