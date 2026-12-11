@import UIKit;

NS_ASSUME_NONNULL_BEGIN

/// One guest app running in its own process, drawn at the full size of this
/// controller's view.
///
/// The process is LiveContainer's `LiveProcess` extension, and the work of
/// starting it and putting its picture on screen is LiveContainer's
/// `AppSceneViewController`, used unchanged. This class is what Harbor adds:
/// a plain full-size presentation in place of LiveContainer's floating
/// windows, and callbacks in terms Harbor's Swift code can use.
///
/// The view has to stay in a window for as long as the guest runs. To put a
/// guest out of sight, hide the view; do not remove it.
NS_SWIFT_UI_ACTOR
@interface HarborGuestSceneController : UIViewController

/// Whether this copy of Harbor can run guests this way at all: the
/// extension has to be inside the app. Some installers strip extensions.
@property (class, nonatomic, readonly) BOOL isAvailable;

- (instancetype)initWithFolderName:(NSString *)folderName
                         container:(NSString *)container NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)name bundle:(nullable NSBundle *)bundle NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

/// The guest's folder under `Documents/Applications`.
@property (nonatomic, readonly, copy) NSString *folderName;
/// The data container it runs with.
@property (nonatomic, readonly, copy) NSString *container;
@property (nonatomic, readonly) BOOL isRunning;

/// The orientations the guest's interface supports right now, as it tells
/// its host: a phone app's player that is portrait until it goes full
/// screen, for instance. Zero until the guest has said.
@property (nonatomic, readonly) UIInterfaceOrientationMask guestOrientations;
/// `guestOrientations` changed.
@property (nonatomic, copy, nullable) void (^onOrientationsChanged)(void);

/// How the guest wants the status bar and the Home indicator, as it tells
/// its host. Answered by this controller's `preferredStatusBarStyle`,
/// `prefersStatusBarHidden`, `prefersHomeIndicatorAutoHidden` and
/// `preferredScreenEdgesDeferringSystemGestures`, which Harbor's window
/// follows while the guest is on screen (`HarborFollowSystemAppearance`).
/// Called when any of them changes.
@property (nonatomic, copy, nullable) void (^onSystemAppearanceChanged)(void);

/// Whether the guest is playing a video or sound, as it reports
/// (`GuestFixes/PlayingReport.m`).
@property (nonatomic, readonly) BOOL guestIsPlaying;
/// Where, in the guest's window, the video it plays is shown, or
/// `CGRectNull`, as it reports (`GuestFixes/PlayingReport.m`).
@property (nonatomic, readonly) CGRect guestVideoFrame;

/// The guest on screen, which taps on the status bar go to, as they would
/// to an app of its own: scrolling to the top. `nil` while Harbor's own
/// interface is.
@property (class, nonatomic, weak, nullable) HarborGuestSceneController *onScreen;

/// The guest could not be started, or stopped with an error while starting.
/// Called on the main thread, as are the others.
@property (nonatomic, copy, nullable) void (^onFailed)(NSString *reason);
/// The guest's process has gone, however that happened.
@property (nonatomic, copy, nullable) void (^onExited)(void);

/// Starts the guest. Call once, after the view is in a window.
- (void)start;
/// Asks the guest to quit, and stops it if it has not within a few seconds.
- (void)terminate;
/// Hands the guest a URL, as iOS would to an app that was opened with one.
- (void)openURL:(NSString *)url;

@end

/// Makes the status bar and the Home indicator of `root`'s window follow the
/// view controller `child` returns, or `root` itself when it returns nil.
///
/// Harbor's window belongs to SwiftUI, whose root controller answers for
/// itself and never asks a child. This gives that one controller a class of
/// its own that asks `child` first. Call again to replace `child`.
NS_SWIFT_UI_ACTOR
void HarborFollowSystemAppearance(UIViewController *root, UIViewController *_Nullable (^child)(void));

/// Tells `root`'s window that what it follows changed.
NS_SWIFT_UI_ACTOR
void HarborUpdateSystemAppearance(UIViewController *root);

/// Picture in Picture for a guest beside Harbor, as LiveContainer gives its
/// windows (its PiPManager): the guest's whole window, in a video call's
/// Picture in Picture window that Harbor owns.
///
/// iOS will not show a guest's own Picture in Picture: it starts it for the
/// app that leaves the screen, Harbor, and SpringBoard will not draw one for
/// an app extension's process. Harbor can show one of its own, though, and
/// move the guest's view into it. The guest is kept in the foreground
/// meanwhile, so a video plays on.
NS_SWIFT_UI_ACTOR
@interface HarborPictureInPicture : NSObject

@property (class, nonatomic, readonly) HarborPictureInPicture *shared;
/// Whether this iPhone or iPad has Picture in Picture.
@property (class, nonatomic, readonly) BOOL isSupported;
/// The guest in Picture in Picture, if any.
@property (nonatomic, readonly, weak, nullable) HarborGuestSceneController *guest;
/// It started when Harbor left the screen, not on request.
@property (nonatomic, readonly) BOOL startedAutomatically;

@property (nonatomic, copy, nullable) void (^onStarted)(HarborGuestSceneController *guest);
/// The user asked for the guest back in Harbor.
@property (nonatomic, copy, nullable) void (^onRestore)(HarborGuestSceneController *guest);
@property (nonatomic, copy, nullable) void (^onStopped)(HarborGuestSceneController *guest);

/// Gets `guest`, the one on screen, ready to go into Picture in Picture by
/// itself when Harbor leaves the screen, if `automatically`. `nil` when
/// Harbor's own interface is on screen. Does nothing while one is shown.
- (void)prepareFor:(nullable HarborGuestSceneController *)guest automatically:(BOOL)automatically;
/// Shows `guest` in Picture in Picture now.
- (void)start:(HarborGuestSceneController *)guest;
- (void)stop;

@end

NS_ASSUME_NONNULL_END
