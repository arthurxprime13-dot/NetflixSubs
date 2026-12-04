//  Netflix's picture in picture: which controller is running, and where the floating
//  window's contents live in the app.
//
//  iOS's floating window shows the video, not the app's screen, so the subtitle layer
//  over the player never appears in it. While picture in picture runs, iOS keeps a
//  window of its own inside the app (PGHostedWindow, a private class; the approach of
//  github.com/wizcheu/PiP) and what is added to it shows in the floating window.

#import <AVKit/AVKit.h>
#import <UIKit/UIKit.h>

// From the dylib's constructor: remembers every picture in picture controller.
void NXPiPInstall(void);
// The controller whose picture in picture is running, nil if none.
AVPictureInPictureController* NXPiPActive(void);
BOOL NXPiPIsHostedWindow(UIWindow* window);
// iOS's window for the floating picture, nil if there is none to be found.
UIWindow* NXPiPWindow(void);
// For the log: every window there is and where the controller's player layer sits.
NSString* NXPiPDescribe(AVPictureInPictureController* controller);
