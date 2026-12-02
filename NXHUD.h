//  Outplayer-style HUD: a dark rounded box with a large line ("0:12 →"), an
//  optional bar, and an optional row of two labels.

#import <UIKit/UIKit.h>

@interface NXHUD : UIVisualEffectView
- (void)showTitle:(NSString*)title
            image:(NSString*)symbol
         fraction:(double)fraction  // < 0 hides the bar
             left:(NSString*)left
            right:(NSString*)right
             hold:(BOOL)hold;  // YES: stays until -hideSoon
- (void)hideSoon;
@end

NSString* NXTime(double seconds);
