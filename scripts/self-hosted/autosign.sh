#!/bin/zsh
# Dictus auto-sign (self-hosted fork).
#
# A free Apple ID signs apps for 7 days only. This script builds Dictus again from
# the espoogy fork and installs it on the iPhone over Wi-Fi, so the app never expires.
# It uses only Apple's own tools (xcodebuild, devicectl) and the Apple ID that is
# already signed in to Xcode. No password is stored here.
#
# launchd runs it once a day at 8 PM (or when the Mac wakes, if it was asleep).
# It does nothing while the signature on the phone has more than 3 days left, so it
# gets 3 tries (days 4, 5, 6) to find the phone before the 7-day signature runs out.
#
# WHY it moves the old profiles aside before it builds: Xcode reuses a cached
# provisioning profile while it is still valid. A re-install with that profile does
# NOT add days. (Nov 12 install reused a profile that expired Nov 13, and the app
# stopped.) With no cached profile, Xcode gets a new one that lasts 7 days.
#
# Run it by hand:   FORCE=1 ~/Library/Application\ Support/DictusAutoSign/Dictus\ AutoSign.app/Contents/MacOS/dictus-autosign
# Log:              ~/Library/Application Support/DictusAutoSign/autosign.log

set -euo pipefail

export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

BASE="$HOME/Library/Application Support/DictusAutoSign"
SRC="$BASE/src"
LOG="$BASE/autosign.log"
STAMP="$BASE/last-success"
REPO="https://github.com/espoogy/dictus-ios.git"
BRANCH="self-hosted"
DEVICE="${DICTUS_DEVICE:-BD3CC89F-741F-5310-9393-000CA0C2CD7B}"   # Josh's iPhone
RENEW_DAYS=3                               # renew when the signature has less left
EXPIRY_FILE="$BASE/installed-profile-expires"   # epoch seconds, from the last install
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
OLD_PROFILES="$BASE/old-profiles"
LOCK="$BASE/.lock"

mkdir -p "$BASE"
exec >>"$LOG" 2>&1
echo "=== $(date)"

# Only one run at a time. A lock older than 2 hours is from a crashed run.
find "$LOCK" -maxdepth 0 -mmin +120 -exec rmdir {} \; 2>/dev/null || true
if ! mkdir "$LOCK" 2>/dev/null; then
  echo "Another run is in progress. Skipping."
  exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

notify() {
  /usr/bin/osascript -e "display notification \"$1\" with title \"Dictus auto-sign\"" || true
}
# A pop-up that stays until it is closed (or 1 hour). For problems only Josh can fix.
alert() {
  /usr/bin/osascript -e "display alert \"Dictus auto-sign\" message \"$1\" giving up after 3600" >/dev/null 2>&1 || true
}
trap 'echo "FAILED"; notify "Re-sign failed. Open the log: ~/Library/Application Support/DictusAutoSign/autosign.log"' ERR

# Expiry date (ISO 8601, UTC) of a provisioning profile file.
profile_expiry() {
  security cms -D -i "$1" 2>/dev/null | plutil -extract ExpirationDate raw - 2>/dev/null
}

# Skip if the signature on the phone still has more than RENEW_DAYS left.
SECONDS_LEFT=0
if [[ -f "$EXPIRY_FILE" ]]; then
  SECONDS_LEFT=$(( $(<"$EXPIRY_FILE") - $(date +%s) ))
fi
if [[ -z "${FORCE:-}" ]] && (( SECONDS_LEFT > RENEW_DAYS * 86400 )); then
  echo "Signature is good until $(date -r "$(<"$EXPIRY_FILE")"). Nothing to do."
  exit 0
fi

# Skip if the phone is not on the network right now. The next run tries again.
# Warn when less than 1 day is left, so there is time to find the phone.
if ! xcrun devicectl list devices 2>/dev/null | grep "$DEVICE" | grep -qE "available|connected"; then
  echo "iPhone not reachable. Will try again later."
  if (( SECONDS_LEFT < 86400 )); then
    notify "Dictus stops working soon. Unlock your iPhone on the same Wi-Fi as this Mac."
  fi
  exit 0
fi

# Make Xcode get new 7-day profiles (see the note at the top).
mkdir -p "$OLD_PROFILES"
for f in "$PROFILES"/*.mobileprovision(N); do
  if security cms -D -i "$f" 2>/dev/null | plutil -extract Name raw - 2>/dev/null | grep -q "io.aequari.dictus"; then
    mv -f "$f" "$OLD_PROFILES/"
  fi
done
find "$OLD_PROFILES" -name "*.mobileprovision" -mtime +30 -delete 2>/dev/null || true

# Get the newest code from your fork.
if [[ ! -d "$SRC/.git" ]]; then
  git clone --branch "$BRANCH" "$REPO" "$SRC"
fi
git -C "$SRC" fetch origin "$BRANCH"
git -C "$SRC" reset --hard "origin/$BRANCH"
echo "Building commit $(git -C "$SRC" rev-parse --short HEAD)"

# Build and sign. -disableAutomaticPackageResolution forces the exact library
# versions in Package.resolved, the ones that were checked.
BUILD_OUT="$BASE/last-build.txt"
if ! xcodebuild build \
  -project "$SRC/Dictus.xcodeproj" \
  -scheme DictusApp \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$BASE/build" \
  -clonedSourcePackagesDirPath "$BASE/packages" \
  -disableAutomaticPackageResolution \
  -allowProvisioningUpdates \
  -quiet >"$BUILD_OUT" 2>&1; then
  grep -E "error:|BUILD FAILED" "$BUILD_OUT" || tail -20 "$BUILD_OUT"
  echo "FAILED"
  # Signing needs the Apple ID in Xcode. Apple signs it out now and then, and only
  # Josh can sign it back in (password + code), so say so in a pop-up.
  if grep -q "No Accounts" "$BUILD_OUT"; then
    rmdir "$LOCK" 2>/dev/null || true   # a run started after sign-in must not wait for the pop-up
    alert "Xcode is signed out of your Apple ID, so Dictus cannot renew. Open Xcode > Settings > Accounts, click +, and sign in with your Apple ID."
  else
    notify "Re-sign failed. Open the log: ~/Library/Application Support/DictusAutoSign/autosign.log"
  fi
  exit 1
fi

APP="$BASE/build/Build/Products/Release-iphoneos/DictusApp.app"
xcrun devicectl device install app --device "$DEVICE" "$APP"

touch "$STAMP"
EXPIRES_ISO=$(profile_expiry "$APP/embedded.mobileprovision")
date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$EXPIRES_ISO" +%s >"$EXPIRY_FILE"
UNTIL=$(date -r "$(<"$EXPIRY_FILE")" "+%a %b %-d, %-I:%M %p")
echo "OK. Signature good until $UNTIL."
notify "Dictus re-installed. Good until $UNTIL."
