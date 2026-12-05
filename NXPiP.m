//  See NXPiP.h.

#import "NXPiP.h"
#import "NXHook.h"
#import "NXLog.h"
#import <objc/message.h>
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

// Every window, iOS's own ones included (a private list: the app's usual lists leave
// those out). Empty if this iOS has no such list.
static NSArray<UIWindow*>* NXInternalWindows(void) {
    SEL every = NSSelectorFromString(@"allWindowsIncludingInternalWindows:onlyVisibleWindows:");
    NSMethodSignature* signature = [UIWindow respondsToSelector:every] ? [UIWindow methodSignatureForSelector:every] : nil;
    if (signature.numberOfArguments != 4 || signature.methodReturnType[0] != '@') {
        return @[];
    }
    id windows = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(UIWindow.class, every, YES, NO);
    return [windows isKindOfClass:NSArray.class] ? windows : @[];
}

// The windows the app's usual lists hold, with or without a scene.
static NSArray<UIWindow*>* NXUsualWindows(void) {
    NSMutableArray<UIWindow*>* windows = [NSMutableArray array];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow* window in UIApplication.sharedApplication.windows) {
        if (![windows containsObject:window]) {
            [windows addObject:window];
        }
    }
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

// Every window there is to be found.
static NSArray<UIWindow*>* NXAllWindows(void) {
    NSMutableArray<UIWindow*>* windows = [NSMutableArray arrayWithArray:NXInternalWindows()];
    for (UIWindow* window in NXUsualWindows()) {
        if (![windows containsObject:window]) {
            [windows addObject:window];
        }
    }
    return windows;
}

UIWindow* NXPiPWindow(CGSize video) {
    for (UIWindow* window in NXAllWindows()) {
        if (NXPiPIsHostedWindow(window) && !window.hidden) {
            return window;
        }
    }
    if (video.width <= 0 || video.height <= 0) {
        return nil;  // (the shape is how the window below is told apart)
    }
    CGSize screen = UIScreen.mainScreen.bounds.size;
    CGFloat longSide = MAX(screen.width, screen.height), shape = video.width / video.height;
    NSArray<UIWindow*>* usual = NXUsualWindows();
    for (UIWindow* window in NXInternalWindows()) {
        CGSize size = window.bounds.size;
        if (window.hidden || ![NSStringFromClass(window.class) isEqualToString:@"UIWindow"] || [usual containsObject:window] ||
            size.width < 40 || size.height < 20 || MAX(size.width, size.height) > longSide * 0.9) {
            continue;
        }
        if (fabs(size.width / size.height - shape) < shape * 0.05) {
            return window;
        }
    }
    return nil;
}

NSString* NXPiPDescribe(AVPictureInPictureController* controller) {
    NSMutableArray<NSString*>* parts = [NSMutableArray array];
    for (UIWindow* window in NXAllWindows()) {
        // (What it holds, in case iOS's floating window goes by another name.)
        NSMutableArray<NSString*>* holds = [NSMutableArray array];
        if (window.rootViewController) {
            [holds addObject:NSStringFromClass(window.rootViewController.class)];
        }
        for (UIView* view in window.subviews) {
            if (holds.count >= 5) {
                break;
            }
            [holds addObject:NSStringFromClass(view.class)];
        }
        [parts addObject:[NSString stringWithFormat:@"%@ %@%@ level %.0f, %lu layers (%@)", NSStringFromClass(window.class),
                                                    NSStringFromCGRect(window.frame), window.hidden ? @" hidden" : @"",
                                                    window.windowLevel, (unsigned long)window.layer.sublayers.count,
                                                    [holds componentsJoinedByString:@", "]]];
    }
    NSMutableArray<NSString*>* chain = [NSMutableArray array];
    for (CALayer* layer = controller.playerLayer; layer && chain.count < 8; layer = layer.superlayer) {
        id owner = layer.delegate;
        [chain addObject:NSStringFromClass([owner isKindOfClass:UIView.class] ? [owner class] : layer.class)];
    }
    return [NSString stringWithFormat:@"iOS %@, PGHostedWindow class %@, %lu in the internal list; windows: %@; player layer %@ in: %@",
                                      UIDevice.currentDevice.systemVersion,
                                      NSClassFromString(@"PGHostedWindow") ? @"exists" : @"missing",
                                      (unsigned long)NXInternalWindows().count, [parts componentsJoinedByString:@" | "],
                                      NSStringFromCGRect(controller.playerLayer.frame), [chain componentsJoinedByString:@" < "]];
}
