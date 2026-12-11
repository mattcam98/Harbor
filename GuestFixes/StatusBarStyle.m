// Built into the tweak loader with LocalNetworkCheck.m, so it runs inside
// guests only, and acts only beside Harbor, in LiveProcess.
//
// Beside Harbor a guest is drawn in Harbor's window and Harbor's status bar
// stands in for its own, which iOS keeps off. iOS tells Harbor whether the
// guest wants the status bar hidden and whether it hides the Home indicator,
// and Harbor's window follows (App/Engine/GuestSceneController.m). The style
// it does not pass on: with its own status bar off, a guest reports the
// default style whatever it asks for (iOS 27, measured on the simulator), so
// an app that asks for white text over a dark top got black, as it does not
// full screen (11 December 2026).
//
// So the guest reports its style itself. Whenever its interface may have
// changed what it asks for (a view controller appearing or going, or asking
// for its status bar to be updated), the style its view controllers ask for
// now is written into what the guest tells its host, where Harbor reads it.
// An app that sets its style through UIApplication instead
// (UIViewControllerBasedStatusBarAppearance off) is read from there. An iOS
// without these interfaces is left as it is.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

// Provided by the engine (LiveContainer's utils.h), which the tweak loader
// links.
@interface NSUserDefaults (HarborStatusBarEngine)
+ (NSDictionary *)guestAppInfo;
+ (bool)isLiveProcess;
@end

@interface UIScene (HarborStatusBarPrivate)
- (id)_FBSScene;
@end

/// The view controller whose status bar style counts, from `controller`
/// down: a presented one that takes over the status bar, or the child a
/// container names.
static UIViewController *HarborStatusBarController(UIViewController *controller) {
    for (int depth = 0; controller && depth < 32; depth++) {
        UIViewController *presented = controller.presentedViewController;
        if (presented && !presented.isBeingDismissed
            && (presented.modalPresentationCapturesStatusBarAppearance
                || presented.modalPresentationStyle == UIModalPresentationFullScreen
                || presented.modalPresentationStyle == UIModalPresentationOverFullScreen)) {
            controller = presented;
            continue;
        }
        UIViewController *child = controller.childViewControllerForStatusBarStyle;
        if (!child) break;
        controller = child;
    }
    return controller;
}

static UIStatusBarStyle HarborStyleFor(UIWindowScene *scene) {
    NSNumber *perController = NSBundle.mainBundle.infoDictionary[@"UIViewControllerBasedStatusBarAppearance"];
    if (perController && !perController.boolValue) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        return UIApplication.sharedApplication.statusBarStyle;
#pragma clang diagnostic pop
    }
    UIWindow *window = scene.keyWindow ?: scene.windows.firstObject;
    return HarborStatusBarController(window.rootViewController).preferredStatusBarStyle;
}

static BOOL HarborReportScheduled;

static void HarborReportStatusBarStyle(void) {
    HarborReportScheduled = NO;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || ![scene respondsToSelector:@selector(_FBSScene)]) continue;
        id hosted = [scene _FBSScene];
        if (![hosted respondsToSelector:@selector(updateClientSettingsWithBlock:)]
            || ![hosted respondsToSelector:@selector(clientSettings)]) {
            continue;
        }
        UIStatusBarStyle style = HarborStyleFor((UIWindowScene *)scene);
        id current = [hosted valueForKey:@"clientSettings"];
        if (![current respondsToSelector:@selector(statusBarStyle)]
            || [[current valueForKey:@"statusBarStyle"] integerValue] == style) {
            continue;
        }
        void (^update)(id) = ^(id settings) {
            if ([settings respondsToSelector:@selector(setStatusBarStyle:)]) {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(settings, @selector(setStatusBarStyle:), style);
            }
        };
        ((void (*)(id, SEL, id))objc_msgSend)(hosted, @selector(updateClientSettingsWithBlock:), update);
    }
}

/// After whatever is changing now has finished, once however many ask.
static void HarborScheduleReport(void) {
    if (HarborReportScheduled) return;
    HarborReportScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        HarborReportStatusBarStyle();
    });
}

static void (*HarborOriginalSetNeedsUpdate)(id, SEL);
static void HarborSetNeedsUpdate(id self, SEL _cmd) {
    HarborOriginalSetNeedsUpdate(self, _cmd);
    HarborScheduleReport();
}

static void (*HarborOriginalDidAppear)(id, SEL, BOOL);
static void HarborDidAppear(id self, SEL _cmd, BOOL animated) {
    HarborOriginalDidAppear(self, _cmd, animated);
    HarborScheduleReport();
}

static void (*HarborOriginalDidDisappear)(id, SEL, BOOL);
static void HarborDidDisappear(id self, SEL _cmd, BOOL animated) {
    HarborOriginalDidDisappear(self, _cmd, animated);
    HarborScheduleReport();
}

static void (*HarborOriginalSetStyle)(id, SEL, UIStatusBarStyle, BOOL);
static void HarborSetStyle(id self, SEL _cmd, UIStatusBarStyle style, BOOL animated) {
    HarborOriginalSetStyle(self, _cmd, style, animated);
    HarborScheduleReport();
}

/// Replaces `selector`'s implementation on `cls` itself and returns the one
/// it had, or NULL when `cls` does not have it.
static IMP HarborReplace(Class cls, SEL selector, IMP replacement) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NULL;
    // Added on the class itself first, so a superclass's is not changed.
    if (class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) {
        return method_getImplementation(method);
    }
    return method_setImplementation(method, replacement);
}

__attribute__((constructor)) static void HarborReportStatusBarStyleBesideHarbor(void) {
    if (NSUserDefaults.guestAppInfo == nil || !NSUserDefaults.isLiveProcess) {
        return;
    }
    Class controller = UIViewController.class;
    HarborOriginalSetNeedsUpdate = (void (*)(id, SEL))HarborReplace(
        controller, @selector(setNeedsStatusBarAppearanceUpdate), (IMP)HarborSetNeedsUpdate);
    HarborOriginalDidAppear = (void (*)(id, SEL, BOOL))HarborReplace(
        controller, @selector(viewDidAppear:), (IMP)HarborDidAppear);
    HarborOriginalDidDisappear = (void (*)(id, SEL, BOOL))HarborReplace(
        controller, @selector(viewDidDisappear:), (IMP)HarborDidDisappear);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    HarborOriginalSetStyle = (void (*)(id, SEL, UIStatusBarStyle, BOOL))HarborReplace(
        UIApplication.class, @selector(setStatusBarStyle:animated:), (IMP)HarborSetStyle);
#pragma clang diagnostic pop
    // The first look, once the app has a scene.
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) {
                                                    HarborScheduleReport();
                                                }];
}
