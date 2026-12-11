// Built into the tweak loader with LocalNetworkCheck.m, so it runs inside
// guests only, and acts only beside Harbor, in LiveProcess.
//
// Tells Harbor whether this guest is playing a video or sound, so Harbor
// can put it into Picture in Picture when Harbor leaves the screen while it
// plays, as a video app's own Picture in Picture starts
// (App/Model/GuestSessions.swift). Harbor cannot tell from outside: iOS
// counts sound from Harbor's own app extension as Harbor's, so Harbor's
// AVAudioSession never reports "other audio" playing (iOS 27, iPad
// simulator, 11 December 2026).
//
// A guest is taken as playing while any AVPlayer it made has a rate other
// than 0, or any AVSampleBufferRenderSynchronizer, which YouTube's own
// player plays through. Written to the app group, under this process's ID,
// when that changes; Harbor reads it there.

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

// Provided by the engine (LiveContainer's utils.h), which the tweak loader
// links.
@interface NSUserDefaults (HarborPlayingEngine)
+ (NSDictionary *)guestAppInfo;
+ (bool)isLiveProcess;
+ (instancetype)lcSharedDefaults;
@end

static NSHashTable *HarborPlayers;
static BOOL HarborReportedPlaying;
static BOOL HarborCheckScheduled;

static NSString *HarborPlayingKey(void) {
    return [NSString stringWithFormat:@"HarborPlaying.%d", NSProcessInfo.processInfo.processIdentifier];
}

static void HarborCheckPlaying(void) {
    HarborCheckScheduled = NO;
    BOOL playing = NO;
    for (id player in HarborPlayers.allObjects) {
        if ([player respondsToSelector:@selector(rate)] && ((float (*)(id, SEL))objc_msgSend)(player, @selector(rate)) != 0) {
            playing = YES;
            break;
        }
    }
    if (playing == HarborReportedPlaying) return;
    HarborReportedPlaying = playing;
    [NSUserDefaults.lcSharedDefaults setBool:playing forKey:HarborPlayingKey()];
}

/// Once whatever is changing now has finished.
static void HarborScheduleCheck(id player) {
    if (player) [HarborPlayers addObject:player];
    if (HarborCheckScheduled) return;
    HarborCheckScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        HarborCheckPlaying();
    });
}

static void (*HarborOriginalPlayerSetRate)(id, SEL, float);
static void HarborPlayerSetRate(id self, SEL _cmd, float rate) {
    HarborOriginalPlayerSetRate(self, _cmd, rate);
    HarborScheduleCheck(self);
}

static void (*HarborOriginalPlay)(id, SEL);
static void HarborPlay(id self, SEL _cmd) {
    HarborOriginalPlay(self, _cmd);
    HarborScheduleCheck(self);
}

static void (*HarborOriginalPause)(id, SEL);
static void HarborPause(id self, SEL _cmd) {
    HarborOriginalPause(self, _cmd);
    HarborScheduleCheck(self);
}

static void (*HarborOriginalSynchronizerSetRate)(id, SEL, float);
static void HarborSynchronizerSetRate(id self, SEL _cmd, float rate) {
    HarborOriginalSynchronizerSetRate(self, _cmd, rate);
    HarborScheduleCheck(self);
}

static void (*HarborOriginalSynchronizerSetRateTime)(id, SEL, float, CMTime);
static void HarborSynchronizerSetRateTime(id self, SEL _cmd, float rate, CMTime time) {
    HarborOriginalSynchronizerSetRateTime(self, _cmd, rate, time);
    HarborScheduleCheck(self);
}

/// Replaces `selector`'s implementation on `cls` itself and returns the one
/// it had, or NULL when `cls` does not have it.
static IMP HarborReplace(Class cls, SEL selector, IMP replacement) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NULL;
    if (class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) {
        return method_getImplementation(method);
    }
    return method_setImplementation(method, replacement);
}

#define HARBOR_HOOK(cls, sel, replacement, original) \
    { IMP previous = HarborReplace(cls, sel, (IMP)replacement); \
      if (previous) original = (__typeof__(original))previous; }

__attribute__((constructor)) static void HarborReportPlayingBesideHarbor(void) {
    if (NSUserDefaults.guestAppInfo == nil || !NSUserDefaults.isLiveProcess) {
        return;
    }
    HarborPlayers = [NSHashTable weakObjectsHashTable];
    [NSUserDefaults.lcSharedDefaults removeObjectForKey:HarborPlayingKey()];

    Class player = AVPlayer.class;
    HARBOR_HOOK(player, @selector(setRate:), HarborPlayerSetRate, HarborOriginalPlayerSetRate)
    HARBOR_HOOK(player, @selector(play), HarborPlay, HarborOriginalPlay)
    HARBOR_HOOK(player, @selector(pause), HarborPause, HarborOriginalPause)
    Class synchronizer = AVSampleBufferRenderSynchronizer.class;
    HARBOR_HOOK(synchronizer, @selector(setRate:), HarborSynchronizerSetRate, HarborOriginalSynchronizerSetRate)
    HARBOR_HOOK(synchronizer, @selector(setRate:time:), HarborSynchronizerSetRateTime, HarborOriginalSynchronizerSetRateTime)

    // A player that stops on its own, or goes away, says nothing.
    [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *timer) {
        HarborCheckPlaying();
    }];
}
