//  See NXPiP.h.

#import "NXPiP.h"
#import "NXHook.h"
#import "NXLog.h"
#import <objc/runtime.h>

static NSHashTable<AVPictureInPictureController*>* gControllers;

void NXPiPInstall(void) {
    gControllers = [NSHashTable weakObjectsHashTable];
    // Netflix gives every controller a delegate; that is where it is noticed.
    BOOL hooked = NXSwapMethod(NSClassFromString(@"AVPictureInPictureController"), @selector(setDelegate:), "v@:@",
                               ^IMP(IMP original) {
        return imp_implementationWithBlock(^(AVPictureInPictureController* controller, id delegate) {
            ((void (*)(id, SEL, id))original)(controller, @selector(setDelegate:), delegate);
            if (!delegate) {
                return;  // being taken apart: not to be held on to
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![gControllers containsObject:controller]) {
                    [gControllers addObject:controller];
                    NXLog(@"pip: a picture in picture controller was set up (delegate %@)", NSStringFromClass([delegate class]));
                }
            });
        });
    });
    if (!hooked) {
        NXLog(@"pip: AVPictureInPictureController is not as expected; no fansub in picture in picture");
    }
}

AVPictureInPictureController* NXPiPActive(void) {
    for (AVPictureInPictureController* controller in gControllers.allObjects) {
        if (controller.pictureInPictureActive) {
            return controller;
        }
    }
    return nil;
}

BOOL NXPiPIsHostedWindow(UIWindow* window) {
    return [NSStringFromClass(window.class) containsString:@"PGHosted"];
}

// Every window the app can see, with or without a scene.
static NSArray<UIWindow*>* NXAllWindows(void) {
    NSMutableArray<UIWindow*>* windows = [NSMutableArray array];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [windows addObjectsFromArray:UIApplication.sharedApplication.windows];
#pragma clang diagnostic pop
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            for (UIWindow* window in ((UIWindowScene*)scene).windows) {
                if (![windows containsObject:window]) {
                    [windows addObject:window];
                }
            }
        }
    }
    return windows;
}

UIWindow* NXPiPWindow(void) {
    for (UIWindow* window in NXAllWindows()) {
        if (NXPiPIsHostedWindow(window) && !window.hidden) {
            return window;
        }
    }
    return nil;
}

NSString* NXPiPDescribe(AVPictureInPictureController* controller) {
    NSMutableArray<NSString*>* parts = [NSMutableArray array];
    for (UIWindow* window in NXAllWindows()) {
        [parts addObject:[NSString stringWithFormat:@"%@ %@%@ level %.0f, %lu layers", NSStringFromClass(window.class),
                                                    NSStringFromCGRect(window.frame), window.hidden ? @" hidden" : @"",
                                                    window.windowLevel, (unsigned long)window.layer.sublayers.count]];
    }
    NSMutableArray<NSString*>* chain = [NSMutableArray array];
    for (CALayer* layer = controller.playerLayer; layer && chain.count < 8; layer = layer.superlayer) {
        id owner = layer.delegate;
        [chain addObject:NSStringFromClass([owner isKindOfClass:UIView.class] ? [owner class] : layer.class)];
    }
    return [NSString stringWithFormat:@"windows: %@; player layer %@ in: %@", [parts componentsJoinedByString:@" | "],
                                      NSStringFromCGRect(controller.playerLayer.frame), [chain componentsJoinedByString:@" < "]];
}
