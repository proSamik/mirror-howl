#!/bin/bash
# One-time setup: checks Xcode and xcodegen, writes your signing config, generates MirrorHowl.xcodeproj.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! xcodebuild -version >/dev/null 2>&1; then
  echo "Xcode is missing. Install Xcode 26 or later from the App Store, open it once, then run this again."
  exit 1
fi
echo "Found $(xcodebuild -version | head -1)."

if ! command -v xcodegen >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    read -r -p "xcodegen is missing. Install it with Homebrew now? [Y/n] " answer
    if [[ "${answer:-Y}" =~ ^[Yy]$ ]]; then brew install xcodegen; else echo "Install it with: brew install xcodegen"; exit 1; fi
  else
    echo "xcodegen is missing. Install Homebrew (https://brew.sh), then: brew install xcodegen"
    exit 1
  fi
fi

config=Config/Signing.local.xcconfig
if [[ ! -f "$config" ]]; then
  echo
  echo "Signing: your Team ID is in Xcode, Settings, Accounts (a free Personal Team works)."
  read -r -p "Team ID (10 characters): " team
  read -r -p "Bundle ID prefix (reverse DNS, for example com.yourname): " prefix
  [[ -n "$team" && -n "$prefix" ]] || { echo "Both are needed."; exit 1; }
  sed -e "s/^DEVELOPMENT_TEAM = .*/DEVELOPMENT_TEAM = $team/" -e "s/^BUNDLE_ID_PREFIX = .*/BUNDLE_ID_PREFIX = $prefix/" \
    Config/Signing.local.xcconfig.example > "$config"
  echo "Wrote $config (git-ignored)."
else
  echo "Using your existing $config."
fi

xcodegen generate
echo
echo "Done. Next: scripts/install-mac.sh, then scripts/install-ios.sh"
