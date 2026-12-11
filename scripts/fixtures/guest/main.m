// A minimal guest app for scripts/guest-smoke-test.sh.
//
// It shows one label and, at launch, writes down what the process looks like
// from the inside. Run normally it is an ordinary app; run inside Harbor, the
// report shows whether the engine made Harbor's process pass for this app.
//
// Built with LEGACY_LIFECYCLE it is an app from before scenes: the app
// delegate owns the window. Most apps that are not recent are like that.

@import UIKit;
@import Security;
@import AVFoundation;

// Beside Harbor (in LiveProcess, which sets LP_HOME_PATH), the scene guest
// plays a second of silence over and over through AVPlayer, as a video app
// plays: Harbor then gets it ready for Picture in Picture when Harbor leaves
// the screen (GuestFixes/PlayingReport.m). Not full screen, where it would
// keep Harbor's own process from being handed back (GuestFixes/HandBack.m).
static AVQueuePlayer *GuestPlayer;
static AVPlayerLooper *GuestLooper;

static void GuestPlaySilenceBesideHarbor(void) {
    if (!getenv("LP_HOME_PATH")) return;
    // A WAV file: 8000 samples of 16-bit silence.
    uint32_t samples = 8000, dataSize = samples * 2;
    NSMutableData *wav = [NSMutableData data];
    void (^u32)(uint32_t) = ^(uint32_t v) { [wav appendBytes:&v length:4]; };
    void (^u16)(uint16_t) = ^(uint16_t v) { [wav appendBytes:&v length:2]; };
    [wav appendBytes:"RIFF" length:4]; u32(36 + dataSize); [wav appendBytes:"WAVE" length:4];
    [wav appendBytes:"fmt " length:4]; u32(16); u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16);
    [wav appendBytes:"data" length:4]; u32(dataSize);
    [wav increaseLengthBy:dataSize];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"silence.wav"]];
    [wav writeToURL:url atomically:YES];

    [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback error:nil];
    [AVAudioSession.sharedInstance setActive:YES error:nil];
    GuestPlayer = [AVQueuePlayer new];
    GuestLooper = [AVPlayerLooper playerLooperWithPlayer:GuestPlayer templateItem:[AVPlayerItem playerItemWithURL:url]];
    [GuestPlayer play];
}

// Whether this process can see Harbor's own secrets, which a guest must
// not. Asks for the items' attributes only, never their contents, and
// returns how many it found, or -1 when the keychain refused to answer.
static NSInteger HarborSecretsVisible(OSStatus *statusOut) {
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"harbor.secrets",
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
        (__bridge id)kSecReturnAttributes: @YES,
    }, &result);
    if (statusOut) *statusOut = status;
    if (status == errSecItemNotFound) return 0;
    if (status != errSecSuccess) return -1;
    NSInteger count = [(__bridge_transfer NSArray *)result count];
    return count;
}

static NSString *KeychainLine(void) {
    OSStatus status = 0;
    NSInteger visible = HarborSecretsVisible(&status);
    if (visible > 0) return [NSString stringWithFormat:@"Harbor's secrets: VISIBLE (%ld)", (long)visible];
    if (visible == 0) return @"Harbor's secrets: not visible";
    return [NSString stringWithFormat:@"Harbor's secrets: keychain error %d", (int)status];
}

#ifndef LEGACY_LIFECYCLE
#define LEGACY_LIFECYCLE 0
#endif

// Asks for what a dark or video app asks for: white status bar text and a
// Home indicator that hides itself. Run beside Harbor, Harbor's window has
// to show them that way (checked in the smoke test's screenshot).
@interface GuestRootController : UIViewController
@end

// Where the player's picture goes: a black 16:9 strip at the top, which
// Harbor's Picture in Picture window should show alone.
@interface GuestVideoView : UIView
@end

@implementation GuestVideoView
+ (Class)layerClass {
    return AVPlayerLayer.class;
}
@end

@implementation GuestRootController
- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}
@end

static UIViewController *MakeRootController(void) {
    UIViewController *controller = [GuestRootController new];
    controller.view.backgroundColor = LEGACY_LIFECYCLE ? UIColor.systemIndigoColor : UIColor.systemTealColor;

    UILabel *label = [UILabel new];
    label.text = [NSString stringWithFormat:@"Hello from the guest\n%@\n\n%@", NSBundle.mainBundle.bundleIdentifier, KeychainLine()];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle1];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [controller.view addSubview:label];

    if (GuestPlayer) {
        GuestVideoView *video = [GuestVideoView new];
        video.backgroundColor = UIColor.blackColor;
        ((AVPlayerLayer *)video.layer).player = GuestPlayer;
        video.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *caption = [UILabel new];
        caption.text = @"Video";
        caption.textColor = UIColor.whiteColor;
        caption.font = [UIFont preferredFontForTextStyle:UIFontTextStyleLargeTitle];
        caption.translatesAutoresizingMaskIntoConstraints = NO;
        [video addSubview:caption];
        [controller.view addSubview:video];
        [NSLayoutConstraint activateConstraints:@[
            [video.topAnchor constraintEqualToAnchor:controller.view.safeAreaLayoutGuide.topAnchor],
            [video.leadingAnchor constraintEqualToAnchor:controller.view.leadingAnchor],
            [video.trailingAnchor constraintEqualToAnchor:controller.view.trailingAnchor],
            [video.heightAnchor constraintEqualToAnchor:video.widthAnchor multiplier:9.0 / 16.0],
            [caption.centerXAnchor constraintEqualToAnchor:video.centerXAnchor],
            [caption.centerYAnchor constraintEqualToAnchor:video.centerYAnchor],
        ]];
    }
    [NSLayoutConstraint activateConstraints:@[
        [label.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
        [label.centerYAnchor constraintEqualToAnchor:controller.view.centerYAnchor],
        [label.widthAnchor constraintLessThanOrEqualToAnchor:controller.view.widthAnchor constant:-32],
    ]];
    return controller;
}

#if !LEGACY_LIFECYCLE
@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = MakeRootController();
    [self.window makeKeyAndVisible];
}
@end
#endif

@interface AppDelegate : UIResponder <UIApplicationDelegate>
#if LEGACY_LIFECYCLE
@property (nonatomic, strong) UIWindow *window;
#endif
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;

    // A preference written here should land in the guest's container, not Harbor's.
    [NSUserDefaults.standardUserDefaults setObject:@"written by the guest" forKey:@"GuestPreference"];

    OSStatus keychainStatus = 0;
    NSInteger secretsVisible = HarborSecretsVisible(&keychainStatus);
    NSDictionary *report = @{
        @"harborSecretsVisible": @(secretsVisible),
        @"keychainStatus": @(keychainStatus),
        @"bundleIdentifier": NSBundle.mainBundle.bundleIdentifier ?: @"",
        @"bundlePath": NSBundle.mainBundle.bundlePath ?: @"",
        @"executablePath": NSBundle.mainBundle.executablePath ?: @"",
        @"home": NSHomeDirectory(),
        @"documents": documents ?: @"",
        @"processName": NSProcessInfo.processInfo.processName,
        @"argv0": NSProcessInfo.processInfo.arguments.firstObject ?: @"",
        @"infoName": NSBundle.mainBundle.infoDictionary[@"CFBundleName"] ?: @"",
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    [data writeToFile:[documents stringByAppendingPathComponent:@"guest-report.json"] atomically:YES];

    // Written a little later, so it only exists if the app got through its
    // launch and is still running.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [@"running" writeToFile:[documents stringByAppendingPathComponent:@"guest-alive.txt"]
                     atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });

#if !LEGACY_LIFECYCLE
    GuestPlaySilenceBesideHarbor();
#endif
#if LEGACY_LIFECYCLE
    // As older apps do: the status bar is hidden while the app launches
    // (UIStatusBarHidden, with UIViewControllerBasedStatusBarAppearance
    // off, set by guest-smoke-test.sh) and shown through UIApplication once
    // it has. Beside Harbor, Harbor's status bar has to come back too.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [application setStatusBarHidden:NO withAnimation:UIStatusBarAnimationNone];
#pragma clang diagnostic pop
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = MakeRootController();
    [self.window makeKeyAndVisible];
#endif
    return YES;
}

#if !LEGACY_LIFECYCLE
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *configuration = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:session.role];
    configuration.delegateClass = SceneDelegate.class;
    return configuration;
}
#endif
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class));
    }
}
