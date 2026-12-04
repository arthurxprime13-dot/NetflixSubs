//  Pinch zoom for Netflix's picture, with Outplayer's levels (NXZoomMath.h).
//
//  The picture is moved with the player view's layer.sublayerTransform: Netflix keeps
//  setting its player layers' frames as if nothing happened, and its controls are
//  untouched. All rectangles here are in the player view's layer coordinates unless
//  said otherwise.

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

// `rect`, in `layer`'s coordinates, in those of `root` (a layer above it) as Netflix
// laid it out: -convertRect: would put the zoom (root's sublayerTransform) into it.
CGRect NXUnzoomed(CGRect rect, CALayer* layer, CALayer* root);

@interface NXZoom : NSObject

- (void)attach:(AVPlayerLayer*)playerLayer host:(UIView*)host;
// Gives Netflix's picture back as Netflix has it. The zoom is kept for the next player.
- (void)detach;
// Each screen refresh: follows the picture, and gives up the zoom when Netflix changes
// its own size (its zoom button).
- (void)refresh;

@property (nonatomic, readonly) BOOL zoomed;
@property (nonatomic, readonly) double factor;  // on screen / as Netflix lays it out
- (CGRect)shown:(CGRect)video;                  // where a rectangle of the picture appears
- (CGRect)screen;                               // the whole screen
- (CGRect)sublayerFrameFor:(CGRect)shown;       // the frame a sublayer needs to appear there

// The pinch; `finger` is the middle of the fingers, in window coordinates.
- (BOOL)beginPinch:(CGPoint)finger;  // NO while there is no picture
- (void)pinch:(double)factor at:(CGPoint)finger;
- (void)endPinch;                    // takes the level within reach
@property (nonatomic, readonly) BOOL pinching;
@property (nonatomic, readonly) int reach;          // which level is within reach, -1 none
@property (nonatomic, readonly) NSString* title;    // that level's name, or the size in %
@property (nonatomic, readonly) NSString* symbol;   // an SF Symbol for it

// Moving a picture larger than the screen (two fingers).
- (BOOL)canDrag;
- (void)beginDrag;
- (void)drag:(CGPoint)translation;
- (void)endDrag;

@end
