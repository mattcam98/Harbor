# Testing on a device

`scripts/check.sh` covers everything the simulator can: unit tests, the app's
tests, and a guest app run inside Harbor (`bash scripts/check.sh guest`).
What the simulator skips is signing, pairing and talking to Apple. These are
the checks to run on a real iPhone before a release.

Use your own Apple ID and devices. Never share a pairing record, a `.p12`,
your password, or screenshots that show them.

## Before you start

- An iPhone on iOS 17 or later with Developer Mode on (Settings › Privacy &
  Security › Developer Mode).
- LocalDevVPN from the App Store.
- A free app slot: a free Apple ID allows three sideloaded apps, Harbor
  included, and ten new App IDs a week. Harbor uses two.
- An unencrypted test app. `bash scripts/build-test-guest.sh` makes
  `dist/HarborTestGuest.ipa`.

## 1. Install with Harbor Setup

On a Mac with Apple silicon, the iPhone connected and unlocked:

    bash scripts/setup-mac.sh --apple-id you@example.com

It asks for your password (not shown, not stored) and Apple's verification
code, signs Harbor and installs it. Run again, it uses the sign-in from last
time and asks for neither. Later runs also work with the iPhone on Wi-Fi
instead of a cable, once Finder shows it there. Trust your Apple ID on the iPhone in
Settings › General › VPN & Device Management, turn on LocalDevVPN and open
Harbor.

Expected: Get Started no longer lists pairing or the certificate, and
Settings › This iPhone says Connected.

## 2. Apps inside Harbor

1. Apps › + › Add from Files, pick the test app. Expected: it's listed.
2. Tap it. Expected: its icon on a plain screen, then the app, with a
   "‹ Harbor" button at the edge that shrinks to a faint "‹" after a few
   seconds. Tapping either returns to Harbor, with the app under Open.
3. Open a second app, touch and hold the button. Expected: a menu to switch
   between them or close one. A switched-to app is where you left it.
4. Go to the Home Screen and tap Harbor's icon. Expected: the app you left,
   with the "‹ Harbor" button for a few seconds. Touch and hold Harbor's
   icon. Expected: the apps you opened last, and Show Harbor.
5. Touch and hold an app › Add to Home Screen and follow the steps.
   Expected: its icon opens it straight away, even after Harbor is closed:
   the app's icon on a plain screen, then the app, without Harbor's own
   screens in between and without the "‹ Harbor" button. With Harbor already
   open on another app, the icon switches to this one.
6. Play a video in an app inside Harbor (YouTube, say) and go to the Home
   Screen. Expected: a Picture in Picture window with just the video in it,
   in its shape, still playing. Its expand button returns to Harbor on that app; its
   close button stops the window, and Harbor's icon then opens the app as
   you left it. With nothing playing, going Home shows no window. Touch
   and hold "‹ Harbor" › Picture in Picture starts one by hand.

If an app won't open beside Harbor, try Open Full Screen and note the app.
An app with a dark top, such as a video player, should show white status
bar text, as it does full screen. Every app should keep the status bar and
its top bar clear of the Dynamic Island, and the "‹ Harbor" button should
shrink to a faint "‹" at the edge after a few seconds, not disappear.

7. Sign in first (section 3), then open the test app full screen. Its
   screen says whether it can see Harbor's secrets. Expected: "Harbor's
   secrets: not visible". "VISIBLE" means the engine's keychain hooks are
   not keeping a well-behaved app away from the Apple ID session, signing
   key and pairing record: report it. Repeat beside Harbor (touch and hold ›
   Open Inside Harbor).

## 3. Sign in, install and renew

1. Settings › Sign In. Expected: a verification code prompt, then your
   Apple ID under Signed In.
2. Apps › + › Install on Home Screen, pick the test app. Expected: the
   banner steps through signing and installing, and the app appears on the
   Home Screen and under On Home Screen.
3. Swipe it › Renew. Expected: its expiry moves forward.
4. Tap Renew next to Harbor's expiry. Expected: a new date about seven days
   out, kept after Harbor is closed and reopened.

## 4. Automatic renewal

1. Open Shortcuts and search the actions for Renew Harbor. Expected: it's
   listed under Harbor without adding anything.
2. Settings › Automatic Renewal, and create the Time of Day automation as
   shown.
3. Tap Harbor's Shortcuts button there, then Renew Harbor. Expected: it
   finishes without Harbor coming to the front, and the status in Harbor
   says Working with the time it ran.
4. Turn off LocalDevVPN and run it again. Expected: after two retries
   Shortcuts shows "Turn on LocalDevVPN".
5. Open Harbor with LocalDevVPN off. Expected: no alert; Settings › This
   iPhone says Paired with a Connect button.
6. Open a video in an app set to Always Open Full Screen, pause it, go to Messages for two
   minutes, then come back from the app switcher. Expected: the same video,
   where you paused it. Then go Home, wait two minutes and run Renew Harbor
   from Shortcuts. Expected: this run may fail with "an internal error
   occurred"; the one after it works, and Harbor's icon then opens Harbor.

## 5. Pair this iPhone (iOS 27 and later)

1. Connect to Wi-Fi and turn on LocalDevVPN.
2. Settings › Pair Again (or Pair This iPhone) › Start. Allow Local Network
   and notifications.
3. Go straight to Settings › Privacy & Security › Developer Mode and tap
   Pair with Harbor. Enter the code from Harbor's notification.
4. Back in Harbor. Expected: Paired, and This iPhone says Connected.
5. Restart the iPhone, turn on LocalDevVPN and open Harbor. Expected: still
   Connected.

If Pair with Harbor doesn't appear, check Settings › Privacy & Security ›
Local Network › Harbor is on, and that the iPhone is on Wi-Fi. Don't tap
Cancel on a Developer Mode prompt: the menu can then vanish until a restart.

## Reporting a failure

Say which step failed and copy the alert's title and text exactly. Remove
your Apple ID and anything that identifies your device.
