// Built into the tweak loader with the other GuestFixes, so it runs inside
// guests only.
//
// An app's CloudKit container needs the iCloud entitlement, and a guest runs
// with Harbor's entitlements, which cannot include iCloud: a free Apple ID
// cannot have it. CloudKit does not fail politely when it is missing: asked
// for a container, it stops the process with a trap. Flighty 3.4.2 asks for
// +[CKContainer defaultContainer] as it starts, so it closed at once, beside
// Harbor and full screen alike (iOS 27.2, 22 November 2026).
//
// So inside Harbor there is no container to be had: asking for one gives
// nil, and the app goes on as if iCloud were unavailable. Calls on a nil
// container do nothing, so sync stays off and nothing else changes. The
// private initialisers are covered too, for code that creates a container
// another way (zxPluginsInject, which apps from some sources carry, does the
// same there); any of these this iOS lacks is left alone.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static id HarborNoContainerClass(id self, SEL _cmd) { return nil; }
static id HarborNoContainerWithIdentifier(id self, SEL _cmd, id identifier) { return nil; }
static id HarborNoContainerInit1(id self, SEL _cmd, id a) { return nil; }
static id HarborNoContainerInit2(id self, SEL _cmd, id a, id b) { return nil; }

static void HarborReplaceIfPresent(Class cls, NSString *selector, IMP replacement) {
    SEL sel = NSSelectorFromString(selector);
    Method method = class_getInstanceMethod(cls, sel);
    if (method) {
        class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(method));
    }
}

static BOOL HarborTurnOffCloudKit(void) {
    Class container = objc_getClass("CKContainer");
    if (!container) {
        return NO;
    }
    Class meta = object_getClass(container);
    HarborReplaceIfPresent(meta, @"defaultContainer", (IMP)HarborNoContainerClass);
    HarborReplaceIfPresent(meta, @"containerWithIdentifier:", (IMP)HarborNoContainerWithIdentifier);
    HarborReplaceIfPresent(container, @"_initWithContainerIdentifier:", (IMP)HarborNoContainerInit1);
    HarborReplaceIfPresent(container, @"_setupWithContainerID:options:", (IMP)HarborNoContainerInit2);
    NSLog(@"[Harbor] iCloud is not available to apps inside Harbor; "
          @"CloudKit gives this app no container instead of closing it.");
    return YES;
}

__attribute__((constructor)) static void HarborCloudKitCheck(void) {
    if (HarborTurnOffCloudKit()) {
        return;
    }
    // CloudKit may be loaded after the app starts.
    __block id observer = [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    HarborTurnOffCloudKit();
                    [NSNotificationCenter.defaultCenter removeObserver:observer];
                    observer = nil;
                }];
}
