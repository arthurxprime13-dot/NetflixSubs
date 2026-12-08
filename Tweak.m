// NXExpiry: reminds you before a sideloaded app's signature runs out. A plain dylib;
// it hooks nothing.
//
// Whenever the app is opened or left, it books local notifications for 1 day and 2 hours
// before the expiry date. iOS then delivers them by itself, with the app closed. In the
// last day it also shows one alert each time the app is started.
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>

static const NSTimeInterval kStartDelay = 3;          // let the app finish opening
static const NSTimeInterval kAlertWindow = 24 * 3600; // the alert shows this close to expiry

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

static NSString* NXWhen(NSDate* date) {
    return [NSDateFormatter localizedStringFromDate:date
                                          dateStyle:NSDateFormatterFullStyle
                                          timeStyle:NSDateFormatterShortStyle];
}

static NSString* NXAppName(void) {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"This app";
}

// Books one reminder `lead` seconds before expiry. The same identifier replaces an
// earlier booking, so calling this again never doubles it.
static void NXBook(UNUserNotificationCenter* center, NSDate* expiry, NSTimeInterval lead, NSString* left, NSString* identifier) {
    NSTimeInterval wait = expiry.timeIntervalSinceNow - lead;
    if (wait < 1) {
        return;  // that moment has passed
    }
    UNMutableNotificationContent* content = [UNMutableNotificationContent new];
    content.title = [NSString stringWithFormat:@"%@ expires in %@", NXAppName(), left];
    content.body = [NSString stringWithFormat:@"Reinstall before %@.", NXWhen(expiry)];
    content.sound = UNNotificationSound.defaultSound;
    UNTimeIntervalNotificationTrigger* trigger = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:wait repeats:NO];
    UNNotificationRequest* request = [UNNotificationRequest requestWithIdentifier:identifier content:content trigger:trigger];
    [center addNotificationRequest:request withCompletionHandler:^(NSError* failed) {
        NSLog(@"[NXExpiry] %@ in %.0f s: %@", identifier, wait, failed ? failed.localizedDescription : @"booked");
    }];
}

static void NXSchedule(void) {
    NSDate* expiry = NXExpiryDate();
    if (!expiry) {
        NSLog(@"[NXExpiry] no expiry date in this app");
        return;
    }
    UNUserNotificationCenter* center = UNUserNotificationCenter.currentNotificationCenter;
    UNAuthorizationOptions options = UNAuthorizationOptionAlert | UNAuthorizationOptionSound;
    [center requestAuthorizationWithOptions:options completionHandler:^(BOOL granted, NSError* error) {
        if (!granted) {
            NSLog(@"[NXExpiry] notifications not allowed: %@", error.localizedDescription);
            return;
        }
        NXBook(center, expiry, 24 * 3600, @"1 day", @"nxexpiry.day");
        NXBook(center, expiry, 2 * 3600, @"2 hours", @"nxexpiry.hours");
    }];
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
static void NXShow(NSString* title, NSString* message, int triesLeft) {
    UIViewController* top = NXTopController();
    if (!top) {
        if (triesLeft > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                NXShow(title, message, triesLeft - 1);
            });
        }
        return;
    }
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [top presentViewController:alert animated:YES completion:nil];
}

static void NXWarnIfClose(void) {
    NSDate* expiry = NXExpiryDate();
    NSTimeInterval left = expiry.timeIntervalSinceNow;
    if (!expiry || left <= 0 || left > kAlertWindow) {
        return;
    }
    long minutes = (long)(left / 60);
    NSString* title = [NSString stringWithFormat:@"%ld h %ld min left", minutes / 60, minutes % 60];
    NXShow(title, [NSString stringWithFormat:@"Reinstall %@ before %@.", NXAppName(), NXWhen(expiry)], 5);
}

__attribute__((constructor)) static void NXExpiryInit(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification* note) {
        static BOOL started;
        BOOL first = !started;
        started = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kStartDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NXSchedule();
            if (first) {
                NXWarnIfClose();  // once each time the app is started
            }
        });
    }];
    // Booked again on the way out, in case the app cleared its pending notifications.
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification* note) {
        NXSchedule();
    }];
}
