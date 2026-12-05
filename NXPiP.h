//  Netflix's picture in picture: which controller is running, and where the floating
//  window's contents live in the app.
//
//  iOS's floating window shows the video, not the app's screen, so the subtitle layer
//  over the player never appears in it. While picture in picture runs, iOS keeps a
//  window of its own inside the app and what is added to it shows in the floating window
//  (the approach of github.com/wizcheu/PiP). Older iOS calls it PGHostedWindow; on
//  iOS 27.0.1 the log showed a plain window, shaped like the video, that only iOS's
//  internal window list holds.

#import <AVKit/AVKit.h>
#import <UIKit/UIKit.h>

// From the dylib's constructor: remembers every picture in picture controller.
void NXPiPInstall(void);
// The controller whose picture in picture is running, nil if none.
AVPictureInPictureController* NXPiPActive(void);
BOOL NXPiPIsHostedWindow(UIWindow* window);
// iOS's window for the floating picture of a video this shape, nil if none is found.
UIWindow* NXPiPWindow(CGSize video);
// For the log: every window there is and where the controller's player layer sits.
NSString* NXPiPDescribe(AVPictureInPictureController* controller);
