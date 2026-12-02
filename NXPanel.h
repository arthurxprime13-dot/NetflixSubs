//  "Fansub Subtitles": a track list placed inside Netflix's own Audio & Subtitles
//  screen, in the empty space under the Audio list, styled like Netflix's lists:
//
//      Fansub Subtitles
//      ✓ Off
//        Dragon Maid S01E01          <- the loaded file, a track you can pick
//        Import Subtitles…
//        Folder: Dragon Maid S1 subs   Stop
//        Delay  −0.5  +1.0 s  +0.5      (while a fansub track is on)

#import <UIKit/UIKit.h>

@protocol NXPanelActions <NSObject>
- (void)panelSelectOff;
- (void)panelSelectTrack;
- (void)panelImport;
- (void)panelChooseFolder;
- (void)panelForgetFolder;
- (void)panelNudgeDelay:(double)step;  // NAN resets
- (void)panelShareLog;
@end

@interface NXPanel : UIView
@property (nonatomic, weak) id<NXPanelActions> actions;

// What the list shows; call -refresh after changing these.
@property (nonatomic, copy) NSString* trackName;  // the loaded file, nil if none
@property (nonatomic) BOOL trackOn;               // the fansub track is selected
@property (nonatomic) double delay;
@property (nonatomic, copy) NSString* folderName;  // nil: no folder
- (void)refresh;
@end
