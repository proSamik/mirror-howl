#!/usr/bin/env bash
#
# Builds and starts the Agent Bridge (Appium WebDriverAgent) on your iPad.
#
#   scripts/install-agent-bridge.sh <device-udid> <team-id> [bundle-id-prefix]
#
#   device-udid       The iPad's identifier. List devices with:  xcrun xctrace list devices
#   team-id           Your Apple Developer Team ID (Xcode > Settings > Accounts). A free Personal Team works,
#                     but its apps expire after 7 days: run this script again to re-sign.
#   bundle-id-prefix  Optional. Default: com.devicemirroring.<team-id>. Bundle IDs must be unique to your team.
#
# Environment (optional):
#   AGENT_BRIDGE_DIR   Where to keep the checkout and build. Default: <repo>/.agent-bridge (git-ignored)
#   AGENT_BRIDGE_ONLY_BUILD=1   Build and install, but do not start it.
#
# Before you run it: turn on Developer Mode on the iPad (Settings > Privacy & Security > Developer Mode),
# connect it to this Mac by cable once (or pair it for wireless debugging in Xcode), and sign in to Xcode
# with the Apple ID of your team. With a free account, trust the developer on the iPad after the first
# install: Settings > General > VPN & Device Management.
#
# WebDriverAgent keeps running only while this script runs. Leave the Terminal window open.

set -euo pipefail

# Pinned source. WebDriverAgent moved from github.com/appium/WebDriverAgent (now only pre-built downloads) into
# the appium-ios monorepo, package packages/webdriveragent. The tag below is its latest release as of 2026-12-09.
WDA_REPO="https://github.com/appium/appium-ios.git"
WDA_TAG="appium-webdriveragent@17.2.1"
WDA_SUBDIR="packages/webdriveragent"
WDA_PORT=8100

usage() {
  sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-1}"
}

[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && usage 0
[[ $# -lt 2 || $# -gt 3 ]] && usage 1

UDID="$1"
TEAM="$2"
if [[ ! "$UDID" =~ ^[0-9A-Fa-f-]{20,}$ ]]; then
  echo "error: '$UDID' does not look like a device UDID. List devices with: xcrun xctrace list devices" >&2
  exit 1
fi
if [[ ! "$TEAM" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "error: '$TEAM' does not look like a Team ID (10 letters and digits, see Xcode > Settings > Accounts)." >&2
  exit 1
fi
TEAM_LOWER="$(echo "$TEAM" | tr '[:upper:]' '[:lower:]')"
PREFIX="${3:-com.devicemirroring.$TEAM_LOWER}"
if [[ ! "$PREFIX" =~ ^[A-Za-z0-9.-]+$ ]]; then
  echo "error: bundle prefix '$PREFIX' may only use letters, digits, dots and hyphens." >&2
  exit 1
fi

for tool in git xcodebuild xcrun; do
  command -v "$tool" >/dev/null || { echo "error: $tool is missing. Install Xcode and its command line tools." >&2; exit 1; }
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${AGENT_BRIDGE_DIR:-$REPO_ROOT/.agent-bridge}"
SRC="$WORK/appium-ios"
DERIVED="$WORK/DerivedData"
mkdir -p "$WORK"

echo "==> Getting WebDriverAgent $WDA_TAG"
if [[ -d "$SRC/.git" ]]; then
  git -C "$SRC" fetch --depth 1 origin "refs/tags/$WDA_TAG:refs/tags/$WDA_TAG"
  git -C "$SRC" checkout --force "tags/$WDA_TAG"
else
  git clone --depth 1 --branch "$WDA_TAG" --filter=blob:none --sparse "$WDA_REPO" "$SRC"
  git -C "$SRC" sparse-checkout set "$WDA_SUBDIR"
fi
WDA="$SRC/$WDA_SUBDIR"
PROJECT="$WDA/WebDriverAgent.xcodeproj"
[[ -d "$PROJECT" ]] || { echo "error: $PROJECT not found. The upstream layout may have changed." >&2; exit 1; }

echo "==> Using bundle IDs $PREFIX.WebDriverAgentRunner and $PREFIX.WebDriverAgentLib"
# Start from the pristine project file, then swap the bundle IDs (Apple requires IDs unique to your team).
git -C "$SRC" checkout -- "$WDA_SUBDIR/WebDriverAgent.xcodeproj/project.pbxproj"
sed -i '' \
  -e "s/com\.facebook\.WebDriverAgentRunner/$PREFIX.WebDriverAgentRunner/g" \
  -e "s/com\.facebook\.WebDriverAgentLib/$PREFIX.WebDriverAgentLib/g" \
  "$PROJECT/project.pbxproj"

COMMON=(
  -project "$PROJECT"
  -scheme WebDriverAgentRunner
  -destination "id=$UDID"
  -derivedDataPath "$DERIVED"
  -allowProvisioningUpdates
  DEVELOPMENT_TEAM="$TEAM"
  CODE_SIGN_STYLE=Automatic
  CODE_SIGN_IDENTITY="Apple Development"
)

echo "==> Building for device $UDID (team $TEAM)"
xcodebuild build-for-testing "${COMMON[@]}"

if [[ "${AGENT_BRIDGE_ONLY_BUILD:-0}" == "1" ]]; then
  echo "==> Built. Start it later with the same command without AGENT_BRIDGE_ONLY_BUILD."
  exit 0
fi

echo "==> Starting the Agent Bridge on the iPad. It listens on port $WDA_PORT on the iPad's Wi-Fi address."
echo "    Keep this window open and the iPad unlocked. Press Control-C to stop it."
echo "    Check it from this Mac with:  curl http://<ipad-wifi-ip>:$WDA_PORT/status"
# WDA_PRODUCT_BUNDLE_IDENTIFIER makes /status report the runner's real bundle ID. Device Mirroring needs it to bring
# the runner to the front for clipboard access (iOS hides the clipboard from apps in the background).
TEST_RUNNER_WDA_PRODUCT_BUNDLE_IDENTIFIER="$PREFIX.WebDriverAgentRunner" \
  xcodebuild test-without-building "${COMMON[@]}" USE_PORT="$WDA_PORT"
