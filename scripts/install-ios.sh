#!/bin/bash
# Builds the iPhone and iPad app and installs it on connected devices: scripts/install-ios.sh [--debug] [UDID|all]
# With no argument it lists the devices it can see. --debug builds the Debug configuration (with the device test hooks
# of docs/file-sharing.md) instead of Release.
set -euo pipefail
cd "$(dirname "$0")/.."
config=Release
if [[ "${1:-}" == "--debug" ]]; then config=Debug; shift; fi
[[ -d MirrorHowl.xcodeproj ]] || scripts/setup.sh

list="$(mktemp)"
trap 'rm -f "$list"' EXIT
xcrun devicectl list devices --json-output "$list" >/dev/null 2>&1 || true
devices() {
  python3 -I -c 'import json,sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    h=d.get("hardwareProperties",{}); p=d.get("deviceProperties",{})
    if h.get("platform")=="iOS" and h.get("udid"): print(h["udid"], p.get("name","?"), sep="\t")' "$list"
}

if [[ $# -eq 0 ]]; then
  echo "Devices this Mac can see (connect one by cable once and trust this Mac if yours is missing):"
  devices | sed 's/^/  /'
  echo "Run: scripts/install-ios.sh <UDID>   or   scripts/install-ios.sh all   (add --debug first for a Debug build)"
  exit 0
fi
if [[ "$1" == "all" ]]; then targets=$(devices | cut -f1); else targets="$1"; fi
[[ -n "$targets" ]] || { echo "No iPhone or iPad found."; exit 1; }

build="$(mktemp -d)"
trap 'rm -f "$list"; rm -rf "$build"' EXIT
echo "Building the iPhone and iPad app ($config)..."
xcodebuild -project MirrorHowl.xcodeproj -scheme MirrorHowl -configuration "$config" -destination 'generic/platform=iOS' \
  -derivedDataPath "$build" -allowProvisioningUpdates -quiet build
app="$build/Build/Products/$config-iphoneos/MirrorHowl.app"
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")

for udid in $targets; do
  echo "Installing on $udid..."
  xcrun devicectl device install app --device "$udid" "$app" >/dev/null
  if ! xcrun devicectl device process launch --device "$udid" "$bundle" >/dev/null 2>&1; then
    echo "  Installed, but it did not open. The first time:"
    echo "  - Turn on Developer Mode: Settings, Privacy & Security, Developer Mode (the device restarts)."
    echo "  - With a free account, trust yourself: Settings, General, VPN & Device Management."
    echo "  Then open Mirror Howl on the device."
  else
    echo "  Opened Mirror Howl."
  fi
done
