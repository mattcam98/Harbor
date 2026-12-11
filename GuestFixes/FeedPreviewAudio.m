// Built into the tweak loader with the other GuestFixes, so it runs inside
// guests only.
//
// YouTube plays a preview of a video in the feed, and the preview can be
// unmuted. Opening a video while its preview played sometimes left the
// preview playing behind the video, heard over it, and still playing after
// the video was closed. Each time it happened another one joined.
// Reported for YouTube with YTLite and uYouEnhanced, sideloaded, and said
// not to happen in the App Store app (uYouEnhanced issues 880 and 979,
// YTLite 530 and 692, the last reported in March 2026, none of them fixed).
//
// What happens, traced on an iPhone with YouTube 21.02.3 and YouPiP inside
// Harbor (11 December 2026): tapping the preview hands its player over for
// the video ("inception", +[YTInlineMutedPlaybackWatchController
// relinquishPlayerViewController:...isIncepting:YES...]), so YouTube does not
// stop it. The watch page then opens the video with a new player and a new
// media player of its own instead of taking that one, which matches the
// reports' "the video starts again from the beginning". The preview's media
// player (an MLHAMQueuePlayer) belongs to no one and plays on, aloud. Why the
// hand-over fails in those builds is not known; this does not depend on it.
//
// YouTube plays one video aloud at a time. So when a media player starts
// playing aloud, any other media player still playing aloud is one YouTube
// has lost track of, and it is paused. The newest always keeps playing, and
// a player that is muted, silent or not playing is never touched. A YouTube
// whose media players are shaped differently is left as it is.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

// Long enough for the new player to have actually started, so a call to
// -play that YouTube takes back at once pauses nothing.
static const NSTimeInterval HarborAudibleCheckDelay = 0.5;

// The media player's -state while it plays: 4 once paused, 0 once ended.
// Its -rate stays 1 when paused, so it does not tell.
static const long long HarborMediaPlayerPlaying = 3;

// The reason YouTube's own -[YTPlayerViewController pause] gives.
static const int HarborPauseReason = 78;

static NSHashTable *HarborMediaPlayers;  // Every media player seen to play, held weakly.
static SEL HarborStateSel, HarborMutedSel, HarborVolumeSel, HarborPauseSel;

typedef void (*HarborPlayIMP)(id, SEL);

static BOOL HarborIsAudible(id player) {
    return ((long long (*)(id, SEL))objc_msgSend)(player, HarborStateSel) == HarborMediaPlayerPlaying
        && !((BOOL (*)(id, SEL))objc_msgSend)(player, HarborMutedSel)
        && ((float (*)(id, SEL))objc_msgSend)(player, HarborVolumeSel) > 0;
}

static void HarborPauseOthersIfAudible(id newest) {
    if (!newest || !HarborIsAudible(newest)) {
        return;
    }
    NSArray *players;
    @synchronized(HarborMediaPlayers) {
        players = HarborMediaPlayers.allObjects;
    }
    for (id player in players) {
        if (player == newest || !HarborIsAudible(player)) {
            continue;
        }
        ((void (*)(id, SEL, int))objc_msgSend)(player, HarborPauseSel, HarborPauseReason);
        NSLog(@"[Harbor] Paused a YouTube %s that was still playing aloud when %s started.",
              object_getClassName(player), object_getClassName(newest));
    }
}

static void HarborAfterPlay(id player) {
    @synchronized(HarborMediaPlayers) {
        [HarborMediaPlayers addObject:player];
    }
    __weak id weakPlayer = player;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(HarborAudibleCheckDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       HarborPauseOthersIfAudible(weakPlayer);
                   });
}

// One replacement per class, each calling that class's own -play.
#define HARBOR_PLAY_HOOK(index)                        \
    static HarborPlayIMP HarborOriginalPlay##index;    \
    static void HarborPlay##index(id self, SEL _cmd) { \
        HarborOriginalPlay##index(self, _cmd);         \
        HarborAfterPlay(self);                         \
    }
HARBOR_PLAY_HOOK(0)
HARBOR_PLAY_HOOK(1)
HARBOR_PLAY_HOOK(2)

// Whether the method exists here with the argument and return types this
// file calls it with, read from YouTube 21.02.3.
static BOOL HarborHasMethod(Method method, const char *types) {
    if (!method) {
        return NO;
    }
    // Compare without the frame offsets, which differ between builds.
    NSString *(^shape)(const char *) = ^NSString *(const char *encoding) {
        NSCharacterSet *digits = NSCharacterSet.decimalDigitCharacterSet;
        return [[[NSString stringWithUTF8String:encoding] componentsSeparatedByCharactersInSet:digits]
            componentsJoinedByString:@""];
    };
    return [shape(method_getTypeEncoding(method)) isEqualToString:shape(types)];
}

// NO while YouTube's classes are not there (yet); YES once there is nothing
// more to do, whether or not anything was changed.
static BOOL HarborWatchMediaPlayers(void) {
    static BOOL done;
    if (done) {
        return YES;
    }
    const char *names[] = {"MLHAMQueuePlayer", "MLHAMPlayer", "MLAVPlayer"};
    HarborPlayIMP *originals[] = {&HarborOriginalPlay0, &HarborOriginalPlay1, &HarborOriginalPlay2};
    IMP replacements[] = {(IMP)HarborPlay0, (IMP)HarborPlay1, (IMP)HarborPlay2};
    if (!objc_getClass(names[0]) && !objc_getClass(names[2])) {
        return NO;
    }
    done = YES;

    HarborStateSel = NSSelectorFromString(@"state");
    HarborMutedSel = NSSelectorFromString(@"muted");
    HarborVolumeSel = @selector(volume);
    HarborPauseSel = NSSelectorFromString(@"pauseWithStoppageReason:");
    HarborMediaPlayers = [NSHashTable weakObjectsHashTable];

    int watched = 0;
    for (int i = 0; i < 3; i++) {
        Class cls = objc_getClass(names[i]);
        if (!cls) {
            continue;
        }
        Method play = class_getInstanceMethod(cls, @selector(play));
        Method muted = class_getInstanceMethod(cls, HarborMutedSel);
        BOOL shaped = HarborHasMethod(play, "v16@0:8")
            && HarborHasMethod(class_getInstanceMethod(cls, HarborPauseSel), "v20@0:8i16")
            && HarborHasMethod(class_getInstanceMethod(cls, HarborStateSel), "q16@0:8")
            && HarborHasMethod(class_getInstanceMethod(cls, HarborVolumeSel), "f16@0:8")
            && (HarborHasMethod(muted, "B16@0:8") || HarborHasMethod(muted, "c16@0:8"));
        if (!shaped) {
            NSLog(@"[Harbor] YouTube's %s plays differently here; leaving it as it is.", names[i]);
            continue;
        }
        *originals[i] = (HarborPlayIMP)method_setImplementation(play, replacements[i]);
        watched++;
    }
    if (watched > 0) {
        NSLog(@"[Harbor] Watching YouTube's media players for two playing aloud at once.");
    }
    return YES;
}

__attribute__((constructor)) static void HarborFeedPreviewAudio(void) {
    if (HarborWatchMediaPlayers()) {
        return;
    }
    // The guest's classes are normally registered before this runs. If they
    // arrive later, try once more when the app has finished launching.
    __block id observer = [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    HarborWatchMediaPlayers();
                    [NSNotificationCenter.defaultCenter removeObserver:observer];
                    observer = nil;
                }];
}
