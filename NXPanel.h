//  "Fansub Subtitles": a section placed inside Netflix's own Audio & Subtitles
//  screen, in the empty space under the Audio list, styled like Netflix's lists.

#import <UIKit/UIKit.h>

@protocol NXPanelActions <NSObject>
- (void)panelLoadFile;
- (void)panelChooseFolder;
- (void)panelForgetFolder;
- (void)panelNudgeDelay:(double)step;  // NAN resets
- (void)panelToggleNetflix;
- (void)panelTurnOff;
- (void)panelShareLog;
@end

@interface NXPanel : UIView
@property (nonatomic, weak) id<NXPanelActions> actions;

// What the section shows; call -refresh after changing these.
@property (nonatomic, copy) NSString* subtitleName;  // nil: none loaded
@property (nonatomic) double delay;
@property (nonatomic, copy) NSString* folderName;  // nil: no folder
@property (nonatomic) BOOL netflixShown;
- (void)refresh;
@end
