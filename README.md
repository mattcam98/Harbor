# Harbor

Install and run your own apps on iPhone with a free Apple ID. Harbor signs
them on the phone, runs them inside itself so they don't count toward
Apple's three-app limit, and renews everything before the seven days a free
Apple ID allows run out.

Harbor brings together what SideStore (signing and renewal on the device),
LiveContainer (running apps inside one container) and iloader (first install
from a computer) each do. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
explains what iOS allows and how Harbor is built.

## What you need

- An iPhone or iPad on iOS 17 or later, with Developer Mode on.
- An Apple ID. A free one works.
- LocalDevVPN, free on the App Store. Harbor reaches the iPhone's own
  install service through it.
- For the first install, a Mac with Apple silicon and a cable. Later
  updates from the Mac also work over Wi-Fi, once Finder shows the iPhone
  there.

## Install

1. Build Harbor Setup (see below) or download it from a release of this
   repository, connect the iPhone and run `install-harbor`. It signs Harbor
   with your Apple ID, installs it, and hands Harbor this iPhone's pairing
   record and its signing certificate. Your password goes only to Apple.
2. On the iPhone, trust your Apple ID in Settings › General › VPN & Device
   Management, then turn on LocalDevVPN.
3. Open Harbor and follow **Get Started**.

On iOS 27 and later Harbor can pair with the iPhone by itself (Settings ›
Pair This iPhone), so a lost pairing record doesn't need the Mac.

## Renewing

A free Apple ID signs apps for seven days. Harbor renews itself and the apps
it installed from the phone:

- **By hand**: tap **Renew** on the Apps tab.
- **Automatically**: Settings › Automatic Renewal sets up a daily Shortcuts
  automation in about a minute. See [docs/SHORTCUTS.md](docs/SHORTCUTS.md).
- **Reminders**: optional notifications two days, one day and two hours
  before Harbor expires.

Times are always shown in the iPhone's own time zone. A profile lasts exactly
seven days, so when the clocks change during that week the expiry time moves
by an hour on the clock, not in fact.

## Updating apps

Harbor remembers which source each app came from and, when you open it,
looks there for a newer version (at most every six hours; pull down on the
Apps tab to look now). Apps with updates are listed under **Updates**: tap
**Update**, or **Update All**. Nothing is updated until you confirm, and
each app keeps its data.

- Updates come only from the source an app was added from. An app added
  from Files gets none. An app added before Harbor remembered sources is
  matched to a source only when that is the one source you've added that
  lists it.
- Only newer versions this iPhone can run are offered, never older ones.
- The confirmation says when an update has no checksum, and in orange when
  the copy you have had one and the update doesn't.
- The download must be the same app (bundle identifier) it updates, or
  nothing is changed.

Settings › App Updates turns the automatic check off.

## Several apps at once, and Picture in Picture

An app opens inside Harbor, filling the screen with its own status bar, so
several can be open at once. The "‹ Harbor" button goes back to Harbor;
after a few seconds it shrinks to a faint "‹" at the edge, which still
works, and you can drag it to either side. Touch and hold it to switch to
another open app or close this one. iOS treats an app inside Harbor as part
of Harbor, so it shares Harbor's card in the app switcher.

When you leave Harbor while the app on screen is playing a video or sound,
Harbor puts it in a Picture in Picture window, as LiveContainer does, and
it keeps playing. The window shows the app's video, in its shape, or the
whole app when it plays sound only. Expand it to go back to the app. It has
no play or skip buttons: use the app's own. "Picture in Picture" in the
"‹ Harbor" button's menu starts one by hand.

For an app's own Picture in Picture, with just the video, touch and hold
the app in the Library and turn on **Always Open Full Screen**. Harbor then
becomes that app each time it opens, as an app opened from LiveContainer
does, and it gets the app's own Picture in Picture and a card of its own in
the app switcher, but only one app runs at a time. To get back to Harbor, close the app in the app switcher. When you
leave the app and it isn't playing anything or in Picture in Picture, it
closes by itself about 30 seconds later, so Harbor opens next time, and the
nightly Renew Harbor automation finds Harbor rather than the app.

## Storage

Settings › Storage shows how much space Harbor and each app inside it take,
and frees what can be freed safely: temporary files left by downloads and
installs, and caches apps fetch again when they need them. Data left behind
by apps that are no longer in Harbor can be deleted there too, after a
confirmation. Harbor also removes its own leftover temporary files each time
it starts.

## Build from source

The core runs anywhere with a Swift 6 toolchain:

```sh
cd Packages/HarborCore
swift test
```

The app needs macOS with Xcode 16 or later and
[XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
git clone --recurse-submodules <this repository>
cd Harbor
bash scripts/generate-project.sh
open Harbor.xcodeproj
```

`generate-project.sh` fetches the submodules, creates `CodeSigning.xcconfig`
from [CodeSigning.xcconfig.sample](CodeSigning.xcconfig.sample) and generates
the project. Put your team identifier in `CodeSigning.xcconfig` to build for a
device. That file is ignored by Git; never commit it, or any certificate,
profile or pairing record.

To build and test everything:

```sh
bash scripts/check.sh
```

It reports each stage and leaves an unsigned `dist/Harbor.ipa`.
[docs/RELEASING.md](docs/RELEASING.md) covers publishing Harbor Setup and the
download page, and [docs/TESTING.md](docs/TESTING.md) testing on a device.

## Privacy

Harbor has no server and collects nothing. Your Apple ID password goes only
to Apple, and is kept only if you turn on Remember Password. The session,
pairing record and signing key stay in the iPhone's keychain, never synced.
Harbor Setup keeps its sign-in and signing key in the Mac's login keychain,
never the password; `harbor-setup-mac forget` removes them.
Signing in uses a public anisette server, which provides a machine identity
for Apple and never sees your Apple ID.

## Licence

AGPL-3.0. Harbor builds on SideStore, minimuxer and LiveContainer, which are
AGPL-3.0.
