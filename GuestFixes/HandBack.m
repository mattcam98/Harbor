// Built into the tweak loader with LocalNetworkCheck.m, so it runs inside
// guests only.
//
// An app opened full screen runs as Harbor's own process: the engine turns
// the process into the app and never loads Harbor's interface in it. If
// that process is still alive, suspended in the background, iOS hands it
// anything addressed to Harbor, such as the Renew Harbor action of the
// nightly Shortcuts automation. The process cannot run it, and Shortcuts
// reports "an internal error occurred" (seen at 04:00 on 19 November 2026
// with YouTube left open full screen). Tapping Harbor's icon likewise
// brings back the app, not Harbor.
//
// Ending the process whenever the app went idle in the background lost
// what the user was doing: leaving a paused YouTube video to answer a
// message for more than half a minute came back to Harbor, not the video
// (11 December 2026). So the process is handed back only when Harbor needs
// it, and otherwise the app is kept as iOS keeps any app:
//
// - From half a day before the next renewal is due, which Harbor writes
//   to its settings whenever it plans its work (`EngineBridge`), the
//   process ends once the app is idle in the background. Whether it is
//   idle is iOS's own call: the process holds a background task for as
//   long as it is in the background. While the app plays audio or shows
//   Picture in Picture, iOS gives it unlimited time and the task never
//   runs out. Once nothing is playing, iOS allows about 30 seconds and then
//   calls the task's expiry handler, just before it would suspend the app.
//   That is when the process ends. Coming back within that time keeps the
//   app as it was. A Harbor that has not written the date yet is treated
//   as due.
// - Otherwise the app is suspended, and comes back as it was. If iOS wakes
//   the suspended process in the background, for the nightly automation or
//   anything else addressed to Harbor, the process ends then, so it is
//   Harbor at the next run at the latest. The run that woke it is not
//   served; that one would have had nothing due to renew.
//
// Either way the app has had didEnterBackground and its own background
// time to save its state, as when iOS ends a suspended app to free memory.
// While the app is suspended, tapping Harbor's icon brings back the app;
// closing it in the app switcher brings back Harbor.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <time.h>

// Provided by the engine (LiveContainer's utils.h), which the tweak loader
// links.
@interface NSUserDefaults (HarborEngine)
/// Harbor's own settings, not the app's.
+ (instancetype)lcUserDefaults;
+ (NSDictionary *)guestAppInfo;
+ (bool)isLiveProcess;
@end

// Written by `EngineBridge.handBackIdleApps(renewalDue:)`.
static NSString *const HarborHandBackFromKey = @"HarborHandBackFrom";

/// Whether Harbor needs its process back soon, for the next renewal.
static BOOL HarborNeedsProcessBack(void) {
    id from = [NSUserDefaults.lcUserDefaults objectForKey:HarborHandBackFromKey];
    if (![from isKindOfClass:NSDate.class]) {
        return YES;
    }
    return [(NSDate *)from timeIntervalSinceNow] <= 0;
}

// Set to UIBackgroundTaskInvalid when watching starts; that is a variable
// UIKit provides, not a constant.
static UIBackgroundTaskIdentifier HarborHandBackTask;

static void HarborStopWatching(void) {
    if (HarborHandBackTask != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:HarborHandBackTask];
        HarborHandBackTask = UIBackgroundTaskInvalid;
    }
}

// MARK: Woken while suspended

// A timer that ticks while the process runs. It cannot tick while the
// process is suspended, so a tick that comes long after the last one means
// iOS has just woken the process.
static NSTimer *HarborWakeTimer;
static uint64_t HarborLastTick;
// Counts returns to the foreground, so a check begun before one is dropped.
static NSUInteger HarborForegroundCount;

// Keeps counting while the iPhone sleeps, as the time suspended does.
static uint64_t HarborNow(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC);
}

static void HarborWatchBackground(void);

static void HarborStopWaitingForWake(void) {
    [HarborWakeTimer invalidate];
    HarborWakeTimer = nil;
}

static void HarborWokenWhileSuspended(void) {
    UIApplication *application = UIApplication.sharedApplication;
    if (application.applicationState != UIApplicationStateBackground) {
        return;
    }
    // A tap on the app's icon also wakes it, and the foreground can arrive
    // just after this: wait a moment before deciding it was iOS.
    NSUInteger foregroundCount = HarborForegroundCount;
    __block UIBackgroundTaskIdentifier task = [application
        beginBackgroundTaskWithName:@"Harbor: tell a wake from the user coming back"
                  expirationHandler:^{
                      exit(0);
                  }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        BOOL stillInBackground = foregroundCount == HarborForegroundCount
            && application.applicationState == UIApplicationStateBackground;
        if (stillInBackground && application.backgroundTimeRemaining > 24 * 3600) {
            // Playing again, from the Lock Screen or headphones: the user's
            // doing, not iOS's. Watch for it going idle once more.
            HarborWatchBackground();
        } else if (stillInBackground) {
            NSLog(@"[Harbor] iOS woke the app open full screen in the background; "
                  @"ending its process so Harbor serves what woke it next time.");
            exit(0);
        }
        [application endBackgroundTask:task];
        task = UIBackgroundTaskInvalid;
    });
}

static void HarborWaitForWake(void) {
    HarborStopWaitingForWake();
    HarborLastTick = HarborNow();
    HarborWakeTimer = [NSTimer timerWithTimeInterval:10 repeats:YES block:^(NSTimer *timer) {
        uint64_t now = HarborNow();
        BOOL wasSuspended = now - HarborLastTick > 60 * NSEC_PER_SEC;
        HarborLastTick = now;
        if (wasSuspended) {
            HarborWokenWhileSuspended();
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:HarborWakeTimer forMode:NSRunLoopCommonModes];
}

// MARK: Idle in the background

static void HarborWatchBackground(void) {
    UIApplication *application = UIApplication.sharedApplication;
    if (HarborHandBackTask != UIBackgroundTaskInvalid
        || application.applicationState != UIApplicationStateBackground) {
        return;
    }
    HarborHandBackTask = [application
        beginBackgroundTaskWithName:@"Harbor: hand the process back when idle"
                  expirationHandler:^{
                      // Unlimited time means something is still playing:
                      // keep watching instead.
                      if (application.backgroundTimeRemaining > 24 * 3600) {
                          HarborStopWatching();
                          HarborWatchBackground();
                          return;
                      }
                      if (HarborNeedsProcessBack()) {
                          NSLog(@"[Harbor] The app open full screen is idle in the background "
                                @"and a renewal is near; ending its process so Harbor opens next time.");
                          exit(0);
                      }
                      // Let iOS suspend it, as it would any app.
                      HarborWaitForWake();
                      HarborStopWatching();
                  }];
}

__attribute__((constructor)) static void HarborHandBackWhenIdle(void) {
    // Only an app running as Harbor's own process; one beside Harbor, in
    // LiveProcess, leaves Harbor's process free.
    if (NSUserDefaults.guestAppInfo == nil || NSUserDefaults.isLiveProcess) {
        return;
    }
    HarborHandBackTask = UIBackgroundTaskInvalid;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
                        HarborWatchBackground();
                    }];
    [center addObserverForName:UIApplicationWillEnterForegroundNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
                        HarborForegroundCount += 1;
                        HarborStopWaitingForWake();
                        HarborStopWatching();
                    }];
}
