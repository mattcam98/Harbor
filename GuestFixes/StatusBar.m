// Built into the tweak loader with LocalNetworkCheck.m, so it runs inside
// guests only, and acts only beside Harbor, in LiveProcess.
//
// Beside Harbor a guest is drawn in Harbor's window, and Harbor's status bar
// is the one on screen over it. Harbor's window shows the status bar as the
// guest asks its host to (App/Engine/GuestSceneController.m). Two things go
// wrong without this file (iOS 27, measured on the simulator and seen on an
// iPhone, 11 December 2026):
//
// - What the guest tells its host. The style it reports is always the
//   default, so an app with a dark top got black text. And an app that
//   hides the status bar while it launches (UIStatusBarHidden in its
//   Info.plist) and shows it through UIApplication afterwards
//   (UIViewControllerBasedStatusBarAppearance off) went on reporting it
//   hidden, so Harbor's window hid its status bar for good. So the guest
//   reports both itself: whenever its interface may have changed what it
//   asks for (a view controller appearing or going, or asking for its
//   status bar to be updated, or a call to UIApplication), what its view
//   controllers or UIApplication ask for now is written into what the guest
//   tells its host, where Harbor reads it.
//
// - What the guest is told. Its UIStatusBarManager reports a hidden status
//   bar 0 points high, and UIApplication no frame at all. Apps that lay out
//   from them rather than from the safe area put their top bar under the
//   Dynamic Island. So while the guest has no status bar of its own, they
//   report the one on screen: Harbor's height (HarborStatusBarHeights,
//   shared by Harbor), shown unless the guest asks for it hidden.
//
// An iOS without these interfaces is left as it is.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

// Provided by the engine (LiveContainer's utils.h), which the tweak loader
// links.
@interface NSUserDefaults (HarborStatusBarEngine)
+ (NSDictionary *)guestAppInfo;
+ (bool)isLiveProcess;
+ (instancetype)lcSharedDefaults;
@end

@interface UIScene (HarborStatusBarPrivate)
- (id)_FBSScene;
@end

#pragma mark - What the guest asks for

static BOOL HarborControllerBased(void) {
    NSNumber *perController = NSBundle.mainBundle.infoDictionary[@"UIViewControllerBasedStatusBarAppearance"];
    return !perController || perController.boolValue;
}

/// What the app last asked UIApplication for, when it does not leave the
/// status bar to its view controllers. Until it asks, its Info.plist's.
static BOOL HarborApplicationHidden;

/// The view controller that decides, from `controller` down: a presented one
/// that takes over the status bar, or the child a container names.
static UIViewController *HarborDeciding(UIViewController *controller, SEL childFor) {
    for (int depth = 0; controller && depth < 32; depth++) {
        UIViewController *presented = controller.presentedViewController;
        if (presented && !presented.isBeingDismissed
            && (presented.modalPresentationCapturesStatusBarAppearance
                || presented.modalPresentationStyle == UIModalPresentationFullScreen
                || presented.modalPresentationStyle == UIModalPresentationOverFullScreen)) {
            controller = presented;
            continue;
        }
        UIViewController *child = ((UIViewController *(*)(id, SEL))objc_msgSend)(controller, childFor);
        if (!child) break;
        controller = child;
    }
    return controller;
}

static UIViewController *HarborRoot(UIWindowScene *scene) {
    UIWindow *window = scene.keyWindow ?: scene.windows.firstObject;
    return window.rootViewController;
}

static UIStatusBarStyle HarborWantedStyle(UIWindowScene *scene) {
    if (!HarborControllerBased()) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        return UIApplication.sharedApplication.statusBarStyle;
#pragma clang diagnostic pop
    }
    return HarborDeciding(HarborRoot(scene), @selector(childViewControllerForStatusBarStyle)).preferredStatusBarStyle;
}

static BOOL HarborWantsHidden(UIWindowScene *scene) {
    if (!HarborControllerBased()) return HarborApplicationHidden;
    // An app's prefersStatusBarHidden may ask whether the status bar is
    // hidden, which asks this: the answer from last time, then.
    static BOOL asking, last;
    if (asking) return last;
    UIViewController *root = HarborRoot(scene);
    if (!root) return HarborApplicationHidden;
    asking = YES;
    last = HarborDeciding(root, @selector(childViewControllerForStatusBarHidden)).prefersStatusBarHidden;
    asking = NO;
    return last;
}

#pragma mark - Telling the host

static BOOL HarborReportScheduled;

static void HarborReport(void) {
    HarborReportScheduled = NO;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || ![scene respondsToSelector:@selector(_FBSScene)]) continue;
        id hosted = [scene _FBSScene];
        if (![hosted respondsToSelector:@selector(updateClientSettingsWithBlock:)]
            || ![hosted respondsToSelector:@selector(clientSettings)]) {
            continue;
        }
        UIStatusBarStyle style = HarborWantedStyle((UIWindowScene *)scene);
        BOOL hidden = HarborWantsHidden((UIWindowScene *)scene);
        id current = [hosted valueForKey:@"clientSettings"];
        BOOL styleKnown = [current respondsToSelector:@selector(statusBarStyle)];
        BOOL hiddenKnown = [current respondsToSelector:@selector(prefersStatusBarHidden)];
        BOOL styleChanged = styleKnown && [[current valueForKey:@"statusBarStyle"] integerValue] != style;
        BOOL hiddenChanged = hiddenKnown && [[current valueForKey:@"prefersStatusBarHidden"] boolValue] != hidden;
        if (!styleChanged && !hiddenChanged) continue;
        void (^update)(id) = ^(id settings) {
            if (styleChanged && [settings respondsToSelector:@selector(setStatusBarStyle:)]) {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(settings, @selector(setStatusBarStyle:), style);
            }
            if (hiddenChanged && [settings respondsToSelector:@selector(setPrefersStatusBarHidden:)]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(settings, @selector(setPrefersStatusBarHidden:), hidden);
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
        HarborReport();
    });
}

#pragma mark - Telling the guest

/// Harbor's status bar height in this orientation, 0 where it has none.
static CGFloat HarborStatusBarHeight(UIInterfaceOrientation orientation) {
    static NSDictionary *heights;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        heights = [NSUserDefaults.lcSharedDefaults dictionaryForKey:@"HarborStatusBarHeights"];
    });
    NSNumber *height = heights[UIInterfaceOrientationIsLandscape(orientation) ? @"landscape" : @"portrait"];
    return [height isKindOfClass:NSNumber.class] ? height.doubleValue : 0;
}

static UIWindowScene *HarborFirstScene(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)scene;
    }
    return nil;
}

/// The status bar on screen over the guest, as the guest's own would be.
static CGRect HarborShownFrame(UIWindowScene *scene) {
    if (!scene) return CGRectZero;
    CGFloat height = HarborStatusBarHeight(scene.interfaceOrientation);
    if (height <= 0 || HarborWantsHidden(scene)) return CGRectZero;
    return CGRectMake(0, 0, scene.coordinateSpace.bounds.size.width, height);
}

static CGFloat (*HarborOriginalManagerDefaultHeight)(id, SEL, UIInterfaceOrientation);
static CGFloat HarborManagerDefaultHeight(UIStatusBarManager *self, SEL _cmd, UIInterfaceOrientation orientation) {
    CGFloat own = HarborOriginalManagerDefaultHeight(self, _cmd, orientation);
    return own > 0 ? own : HarborStatusBarHeight(orientation);
}

/// Whether iOS gave the guest a status bar of its own, which it then
/// describes itself. Asks only iOS's default height, which asks neither of
/// the two below: UIKit's `statusBarFrame` asks `isStatusBarHidden`.
static BOOL HarborHasOwnStatusBar(UIStatusBarManager *manager) {
    if (!HarborOriginalManagerDefaultHeight) return YES;
    UIWindowScene *scene = HarborFirstScene();
    UIInterfaceOrientation orientation = scene ? scene.interfaceOrientation : UIInterfaceOrientationPortrait;
    SEL selector = NSSelectorFromString(@"defaultStatusBarHeightInOrientation:");
    return HarborOriginalManagerDefaultHeight(manager, selector, orientation) > 0;
}

static CGRect (*HarborOriginalManagerFrame)(id, SEL);
static CGRect HarborManagerFrame(UIStatusBarManager *self, SEL _cmd) {
    if (HarborHasOwnStatusBar(self)) return HarborOriginalManagerFrame(self, _cmd);
    return HarborShownFrame(HarborFirstScene());
}

static BOOL (*HarborOriginalManagerHidden)(id, SEL);
static BOOL HarborManagerHidden(UIStatusBarManager *self, SEL _cmd) {
    if (HarborHasOwnStatusBar(self)) return HarborOriginalManagerHidden(self, _cmd);
    return HarborShownFrame(HarborFirstScene()).size.height <= 0;
}

static CGRect (*HarborOriginalApplicationFrame)(id, SEL);
static CGRect HarborApplicationFrame(UIApplication *self, SEL _cmd) {
    CGRect own = HarborOriginalApplicationFrame(self, _cmd);
    if (!CGRectIsNull(own) && !CGRectIsInfinite(own) && own.size.height > 0 && isfinite(own.origin.x)) return own;
    UIWindowScene *scene = HarborFirstScene();
    return scene.statusBarManager ? scene.statusBarManager.statusBarFrame : own;
}

static BOOL (*HarborOriginalApplicationHidden)(id, SEL);
static BOOL HarborApplicationIsHidden(UIApplication *self, SEL _cmd) {
    UIWindowScene *scene = HarborFirstScene();
    return scene.statusBarManager ? scene.statusBarManager.statusBarHidden : HarborOriginalApplicationHidden(self, _cmd);
}

#pragma mark - Noticing changes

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

static void (*HarborOriginalSetHiddenAnimation)(id, SEL, BOOL, UIStatusBarAnimation);
static void HarborSetHiddenAnimation(id self, SEL _cmd, BOOL hidden, UIStatusBarAnimation animation) {
    HarborApplicationHidden = hidden;
    HarborOriginalSetHiddenAnimation(self, _cmd, hidden, animation);
    HarborScheduleReport();
}

static void (*HarborOriginalSetHiddenAnimated)(id, SEL, BOOL, BOOL);
static void HarborSetHiddenAnimated(id self, SEL _cmd, BOOL hidden, BOOL animated) {
    HarborApplicationHidden = hidden;
    HarborOriginalSetHiddenAnimated(self, _cmd, hidden, animated);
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

__attribute__((constructor)) static void HarborStatusBarBesideHarbor(void) {
    if (NSUserDefaults.guestAppInfo == nil || !NSUserDefaults.isLiveProcess) {
        return;
    }
    HarborApplicationHidden = [NSBundle.mainBundle.infoDictionary[@"UIStatusBarHidden"] boolValue];

    Class controller = UIViewController.class;
    Class application = UIApplication.class;
    Class manager = UIStatusBarManager.class;
    // Each original is set only when the class has the method, which every
    // replacement calls; without it the method is not replaced.
    IMP previous;
#define HARBOR_HOOK(cls, sel, replacement, original) \
    previous = HarborReplace(cls, sel, (IMP)replacement); \
    if (previous) original = (__typeof__(original))previous;

    HARBOR_HOOK(controller, @selector(setNeedsStatusBarAppearanceUpdate), HarborSetNeedsUpdate, HarborOriginalSetNeedsUpdate)
    HARBOR_HOOK(controller, @selector(viewDidAppear:), HarborDidAppear, HarborOriginalDidAppear)
    HARBOR_HOOK(controller, @selector(viewDidDisappear:), HarborDidDisappear, HarborOriginalDidDisappear)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    HARBOR_HOOK(application, @selector(setStatusBarStyle:animated:), HarborSetStyle, HarborOriginalSetStyle)
    HARBOR_HOOK(application, @selector(setStatusBarHidden:withAnimation:), HarborSetHiddenAnimation, HarborOriginalSetHiddenAnimation)
    HARBOR_HOOK(application, @selector(setStatusBarHidden:animated:), HarborSetHiddenAnimated, HarborOriginalSetHiddenAnimated)
    HARBOR_HOOK(application, @selector(statusBarFrame), HarborApplicationFrame, HarborOriginalApplicationFrame)
    HARBOR_HOOK(application, @selector(isStatusBarHidden), HarborApplicationIsHidden, HarborOriginalApplicationHidden)
#pragma clang diagnostic pop
    // The frame and whether it is hidden only where iOS's default height
    // tells whether the guest has a status bar of its own.
    HARBOR_HOOK(manager, NSSelectorFromString(@"defaultStatusBarHeightInOrientation:"), HarborManagerDefaultHeight, HarborOriginalManagerDefaultHeight)
    if (HarborOriginalManagerDefaultHeight) {
        HARBOR_HOOK(manager, @selector(statusBarFrame), HarborManagerFrame, HarborOriginalManagerFrame)
        HARBOR_HOOK(manager, @selector(isStatusBarHidden), HarborManagerHidden, HarborOriginalManagerHidden)
    }
#undef HARBOR_HOOK

    // The first look, once the app has a scene.
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) {
                                                    HarborScheduleReport();
                                                }];
}
