#!/bin/bash
# Builds the Mac app (Release, signed with your team) and installs it as /Applications/Mirror Howl.app, then opens it.
# CONFIGURATION=Debug scripts/install-mac.sh installs a Debug build instead (no lock at launch).
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -d MirrorHowl.xcodeproj ]] || scripts/setup.sh

config="${CONFIGURATION:-Release}"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
echo "Building the Mac app ($config)..."
xcodebuild -project MirrorHowl.xcodeproj -scheme MirrorHowlMac -configuration "$config" -destination 'platform=macOS' \
  -derivedDataPath "$build" -allowProvisioningUpdates -quiet build
app="$build/Build/Products/$config/Mirror Howl.app"

# One copy only: quit the running app, replace it, and forget the build folder's copy.
osascript -e 'tell application "Mirror Howl" to quit' >/dev/null 2>&1 || true
sleep 1
rm -rf "/Applications/Mirror Howl.app"
ditto "$app" "/Applications/Mirror Howl.app"
# Make Launch Services forget every other copy (old builds, Xcode's DerivedData), so the camera extension and
# Spotlight use this one.
lsr=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$lsr" -u "$app" 2>/dev/null || true
"$lsr" -dump 2>/dev/null | sed -n 's/^path: *\(.*\/Mirror Howl\.app\).*/\1/p' | sort -u | while read -r stale; do
  [[ "$stale" == "/Applications/Mirror Howl.app" ]] || "$lsr" -u "$stale" 2>/dev/null || true
done
"$lsr" -f "/Applications/Mirror Howl.app"
open "/Applications/Mirror Howl.app"
echo "Installed /Applications/Mirror Howl.app and opened it."
