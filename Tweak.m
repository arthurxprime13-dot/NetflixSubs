// NXExpiry, test version: shows whether a sideloaded app can post a local
// notification, and the date its signature runs out. A plain dylib; it hooks nothing.
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>

static const NSTimeInterval kStartDelay = 3;   // let the app finish opening
static const NSTimeInterval kNoticeDelay = 15; // time to leave the app
static NSString* const kNoticeID = @"nxexpiry.test";

// ExpirationDate from the provisioning profile the app was signed with. The file is a
// signed envelope around a plain XML property list.
static NSDate* NXExpiryDate(void) {
    NSString* path = [NSBundle.mainBundle pathForResource:@"embedded" ofType:@"mobileprovision"];
    NSData* data = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (!data) {
        return nil;
    }
    NSRange all = NSMakeRange(0, data.length);
    NSRange start = [data rangeOfData:[@"<?xml" dataUsingEncoding:NSASCIIStringEncoding] options:0 range:all];
    NSRange end = [data rangeOfData:[@"</plist>" dataUsingEncoding:NSASCIIStringEncoding] options:0 range:all];
    if (start.location == NSNotFound || end.location == NSNotFound || end.location < start.location) {
        return nil;
    }
    NSData* xml = [data subdataWithRange:NSMakeRange(start.location, NSMaxRange(end) - start.location)];
    id profile = [NSPropertyListSerialization propertyListWithData:xml options:0 format:NULL error:NULL];
    id date = [profile isKindOfClass:NSDictionary.class] ? profile[@"ExpirationDate"] : nil;
    return [date isKindOfClass:NSDate.class] ? date : nil;
}

static NSString* NXExpiryText(NSDate* date) {
    if (!date) {
        return @"Expiry date: not found in this app.";
    }
    NSString* when = [NSDateFormatter localizedStringFromDate:date
                                                    dateStyle:NSDateFormatterFullStyle
                                                    timeStyle:NSDateFormatterShortStyle];
    long hours = (long)(date.timeIntervalSinceNow / 3600);
    return [NSString stringWithFormat:@"Signature expires %@ (%ld days %ld hours left).", when, hours / 24, hours % 24];
}

static UIViewController* NXTopController(void) {
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive || ![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        for (UIWindow* window in ((UIWindowScene*)scene).windows) {
            if (!window.isKeyWindow) {
                continue;
            }
            UIViewController* top = window.rootViewController;
            while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
                top = top.presentedViewController;
            }
            return top;
        }
    }
    return nil;
}

// Tried a few times: the app may still be putting its first screen up.
static void NXShow(NSString* message, int triesLeft) {
    UIViewController* top = NXTopController();
    if (!top) {
        if (triesLeft > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                NXShow(message, triesLeft - 1);
            });
        }
        return;
    }
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Notification test"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [top presentViewController:alert animated:YES completion:nil];
}

static void NXFinish(NSString* result) {
    NSString* message = [NSString stringWithFormat:@"%@\n\n%@", result, NXExpiryText(NXExpiryDate())];
    NSLog(@"[NXExpiry] %@", message);
    dispatch_async(dispatch_get_main_queue(), ^{
        NXShow(message, 5);
    });
}

static void NXRunTest(void) {
    UNUserNotificationCenter* center = UNUserNotificationCenter.currentNotificationCenter;
    UNAuthorizationOptions options = UNAuthorizationOptionAlert | UNAuthorizationOptionSound;
    [center requestAuthorizationWithOptions:options completionHandler:^(BOOL granted, NSError* error) {
        if (!granted) {
            NXFinish([NSString stringWithFormat:@"Notifications are not allowed for this app%@. Turn them on in iPhone Settings > "
                                                @"Notifications, then reopen the app.",
                                                error ? [@": " stringByAppendingString:error.localizedDescription] : @""]);
            return;
        }
        UNMutableNotificationContent* content = [UNMutableNotificationContent new];
        NSString* name = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"This app";
        content.title = [NSString stringWithFormat:@"Test: %@ can notify you", name];
        content.body = NXExpiryText(NXExpiryDate());
        content.sound = UNNotificationSound.defaultSound;
        UNTimeIntervalNotificationTrigger* trigger = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:kNoticeDelay
                                                                                                        repeats:NO];
        UNNotificationRequest* request = [UNNotificationRequest requestWithIdentifier:kNoticeID content:content trigger:trigger];
        [center addNotificationRequest:request withCompletionHandler:^(NSError* failed) {
            NXFinish(failed ? [@"The test notification could not be scheduled: " stringByAppendingString:failed.localizedDescription]
                            : [NSString stringWithFormat:@"Allowed. A test notification arrives in %.0f seconds: go to the Home "
                                                         @"Screen now to see it.", kNoticeDelay]);
        }];
    }];
}

__attribute__((constructor)) static void NXExpiryInit(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification* note) {
        static BOOL started;
        if (started) {
            return;  // once each time the app is started
        }
        started = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kStartDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NXRunTest();
        });
    }];
}
