//  The Fansub menu: a floating Liquid Glass panel opened from the tweak's button in
//  Netflix's top bar (next to cast / picture in picture / lock), laid out like a
//  player settings menu:
//
//      Subtitles ─────────────────────────────
//      [cc]  Fansub Track                  (switch)
//            Dragon Maid S01E01
//      [↓]   Import Subtitles                    ›
//      [📁]  Episode Folder                   Stop
//            Dragon Maid S1 subs
//      Timing ────────────────────────────────
//      [⏱]  Delay                     (−) +1.0 s (+)
//      Video ─────────────────────────────────
//      [▢]  Full Quality                  (switch)
//      Help ──────────────────────────────────
//      [📄]  Share Debug Log                     ›

#import <UIKit/UIKit.h>

@protocol NXPanelActions <NSObject>
- (void)panelSelectOff;
- (void)panelSelectTrack;
- (void)panelImport;
- (void)panelChooseFolder;
- (void)panelForgetFolder;
- (void)panelNudgeDelay:(double)step;  // NAN resets
- (void)panelShareLog;
- (void)panelClose;
- (void)panelMatchTiming;
- (void)panelAlignToFrame;                 // the nearest sign / line starts on this frame
- (void)panelStepFrame:(NSInteger)count;   // pause and move one frame back (-1) / forward (+1)        // starts, or cancels a running, timing match
- (void)panelSetStats:(BOOL)on;  // the stats panel
- (void)panelSetFullQuality:(BOOL)on;  // let through streams Netflix's filter rejects
- (void)panelSetStreamDiagnostics:(BOOL)on;
@end

// The tweak's Liquid Glass: iOS 26's clear glass with a dark tint (nil before iOS 26).
UIVisualEffect* NXGlassEffect(void);

@interface NXMenu : UIView
@property (nonatomic, weak) id<NXPanelActions> actions;

// What the menu shows; call -refresh after changing these.
@property (nonatomic, copy) NSString* trackName;  // the loaded file, nil if none
@property (nonatomic) BOOL trackOn;               // the fansub track is selected
@property (nonatomic) double delay;
@property (nonatomic, copy) NSString* folderName;  // nil: no folder
@property (nonatomic, copy) NSString* showName;    // the show playing, nil if unknown
@property (nonatomic) BOOL matching;               // a timing match is running
@property (nonatomic, copy) NSString* matchStatus; // the match row's detail line
@property (nonatomic) BOOL statsOn;
@property (nonatomic) BOOL fullQualityOn;
@property (nonatomic) BOOL streamDiagnosticsOn;
- (void)refresh;

// The menu's size for a width, no taller than maxHeight (it scrolls beyond that).
- (CGSize)sizeForWidth:(CGFloat)width maxHeight:(CGFloat)maxHeight;

// For opening and closing like iOS's own menus, which grow out of their button: the
// glass is drawn into `source` (in the menu's coordinates) with the rows faded out,
// or back to the whole menu. Animate by calling these in an animation block.
- (void)collapseInto:(CGRect)source;
- (void)expand;
@end
