#!/usr/bin/env bash
# Installs Harbor on a connected iPhone from this Mac, signed with your own
# Apple ID, without Xcode doing the signing or the installing.
#
#   scripts/setup-mac.sh [--apple-id you@example.com] [--udid ID] [--ipad]
#
# Run it in Terminal on the Mac, with the iPhone unlocked and on a cable, or,
# to update a Harbor already set up, on the same Wi-Fi once Finder shows it
# there ("Show this iPhone when on Wi-Fi"). The first run asks for your Apple
# ID password on the keyboard; it is used once to sign in to Apple and is not
# stored or sent anywhere else. The sign-in is kept in the Mac's login
# keychain, so later runs ask again only once Apple ends it.
#
# What it does:
#   1. builds the two halves of Harbor Setup and an unsigned copy of Harbor,
#      always from the current source;
#   2. checks that copy against its recorded digest;
#   3. asks Apple, without touching any account, whether it accepts sign-in
#      from this Mac;
#   4. signs in, signs Harbor, installs it, and gives it a pairing file and
#      its signing certificate.
#
# Needs the Xcode command line tools (to build) and Rust (brew install rustup).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"

echo "Building the part that talks to the iPhone…"
(cd Setup && cargo build --release --quiet)
tool="$PWD/Setup/target/release/harbor-setup"

echo "Building the part that signs in and signs…"
# Unicorn's prebuilt library targets a newer macOS and the linker says so
# once per object file. Other output is shown only if the build fails.
log=$(mktemp)
if ! (cd Packages/HarborSigning && swift build -c release --force-resolved-versions --product harbor-setup-mac) > "$log" 2>&1; then
  grep -v "was built for newer 'macOS' version" "$log" >&2
  rm -f "$log"
  exit 1
fi
rm -f "$log"
signer="$PWD/Packages/HarborSigning/.build/release/harbor-setup-mac"

# Always from the current source: an IPA left in dist/ by an earlier build
# would install an old Harbor without saying so.
echo "Building Harbor…"
bash scripts/check.sh ipa > /dev/null || { echo "Building Harbor failed; see build/check-logs/ipa.log" >&2; exit 1; }
"$tool" verify dist/Harbor.ipa --sha256 "$(cut -d' ' -f1 dist/Harbor.ipa.sha256)"

"$signer" check
exec "$signer" install --ipa dist/Harbor.ipa --tool "$tool" "$@"
