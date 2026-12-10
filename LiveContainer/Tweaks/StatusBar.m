//
//  StatusBar.m
//  LiveContainer
//
//  Force-hide the status bar when LCForceFullScreen is enabled.
//  Swizzles UIViewController.prefersStatusBarHidden so it always returns YES.
//  Settings are read from the App Group UserDefaults on every call,
//  so toggling the switch takes effect immediately without restart.
//

#import <UIKit/UIKit.h>
#import "LCSharedUtils.h"
#import "utils.h"

static NSString *const kLCForceFullScreenKey = @"LCForceFullScreen";

// Cached App Group UserDefaults — created ONCE, used on every
// prefersStatusBarHidden call. Avoids alloc-init + suite lookup
// on a hot path that fires during every VC appearance / rotation / tab switch.
static NSUserDefaults *gStatusBarDefaults = nil;

static inline BOOL LCIsFullScreenEnabled(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gStatusBarDefaults = [[NSUserDefaults alloc] initWithSuiteName:[LCSharedUtils appGroupID]];
        if (!gStatusBarDefaults) gStatusBarDefaults = NSUserDefaults.standardUserDefaults;
    });
    return [gStatusBarDefaults boolForKey:kLCForceFullScreenKey];
}

@implementation UIViewController(LCStatusBar)

- (BOOL)lc_prefersStatusBarHidden {
    if (LCIsFullScreenEnabled()) {
        return YES;
    }
    return [self lc_prefersStatusBarHidden]; // call original
}

@end

void LCStatusBarHooksInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [UIViewController class];
        SEL origSel = @selector(prefersStatusBarHidden);
        SEL swizSel = @selector(lc_prefersStatusBarHidden);

        // Add our swizzle method if not present
        Method swizMethod = class_getInstanceMethod(cls, swizSel);
        class_addMethod(cls, swizSel,
                        method_getImplementation(swizMethod),
                        method_getTypeEncoding(swizMethod));

        // Swap
        swizzle(cls, origSel, swizSel);
    });
}
