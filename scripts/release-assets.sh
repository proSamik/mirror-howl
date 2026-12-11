#!/bin/bash
# Builds the files people install directly for the current version (project.yml MARKETING_VERSION) and uploads them
# to the matching GitHub release (v<version>):
#
#   Mirror-Howl-<version>.dmg           Mac app, Developer ID signed, notarized and stapled
#   Mirror-Howl-<version>-sideload.ipa  iPhone and iPad app for AltStore, Sideloadly and similar (re-signed by them)
#   Mirror-Howl-<version>.apk           Android app, signed with the release key in ~/.mirror-howl
#   SHA256SUMS.txt                      checksums of the above
#
#   scripts/release-assets.sh                 build everything and upload it
#   scripts/release-assets.sh --no-upload     build only (files stay in the output folder)
#   scripts/release-assets.sh --testflight    also archive the iPhone and iPad app and upload it to TestFlight
#   scripts/release-assets.sh --only mac,ios,android   build only some of them
#
# Maintainer-only: it needs the Developer ID Application and (for --testflight) Apple Distribution identities in the
# keychain, an App Store Connect API key, and the profiles named below. Settings (none are committed):
#   Config/Signing.local.xcconfig   DEVELOPMENT_TEAM
#   ~/.mirror-howl/release.env      ASC_KEY_ID=..., ASC_ISSUER_ID=..., optional ASC_KEY_PATH, RELEASE_BUNDLE_PREFIX
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

UPLOAD=1 TESTFLIGHT=0 ONLY="mac,ios,android"
while [ $# -gt 0 ]; do
  case "$1" in
    --no-upload) UPLOAD=0 ;;
    --testflight) TESTFLIGHT=1 ;;
    --only) ONLY="${2:?--only needs a list}"; shift ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
  shift
done
want() { [[ ",$ONLY," == *",$1,"* ]]; }
say() { printf '\n==> %s\n' "$*"; }
fail() { printf '\n%s\n' "$*" >&2; exit 1; }

# --- Settings ---------------------------------------------------------------------------------------------------
[ -f "$HOME/.mirror-howl/release.env" ] && . "$HOME/.mirror-howl/release.env"
PREFIX="${RELEASE_BUNDLE_PREFIX:-com.prosamik}"
REPO="${RELEASE_REPO:-proSamik/mirror-howl}"
TEAM="$(sed -n 's/^DEVELOPMENT_TEAM *= *\([A-Z0-9]*\).*/\1/p' Config/Signing.local.xcconfig 2>/dev/null | tail -1)"
[ -n "$TEAM" ] || fail "Set DEVELOPMENT_TEAM in Config/Signing.local.xcconfig."
: "${ASC_KEY_ID:?Set ASC_KEY_ID in ~/.mirror-howl/release.env}"
: "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID in ~/.mirror-howl/release.env}"
ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"
[ -f "$ASC_KEY_PATH" ] || fail "App Store Connect key not found: $ASC_KEY_PATH"
NOTARY=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")

VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([0-9.]*\)"\{0,1\}$/\1/p' project.yml | head -1)"
IOS_BUILD="$(sed -n 's/^ *IOS_BUILD_NUMBER: *"\{0,1\}\([0-9]*\)"\{0,1\}$/\1/p' project.yml | head -1)"
MAC_BUILD="$(sed -n 's/^ *MAC_BUILD_NUMBER: *"\{0,1\}\([0-9]*\)"\{0,1\}$/\1/p' project.yml | head -1)"
TAG="v$VERSION"
# The release tag must exist and be part of HEAD (later commits only raise IOS_BUILD_NUMBER), with nothing uncommitted.
if ! git merge-base --is-ancestor "$TAG" HEAD 2>/dev/null || [ -n "$(git status --porcelain)" ]; then
  [ "${ALLOW_UNTAGGED:-0}" = 1 ] || fail "HEAD is not a clean checkout of $TAG. Tag the release first (or ALLOW_UNTAGGED=1 to build anyway)."
fi
OUT="${RELEASE_OUT:-$ROOT/build/release-$VERSION}"
WORK="$OUT/work"
rm -rf "$WORK" && mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT
echo "Mirror Howl $VERSION (iPhone and iPad $IOS_BUILD, Mac $MAC_BUILD), bundle ids $PREFIX.mirrorhowl*, output $OUT"

# Built unsigned and signed below with the release identities. TeamIdentifierPrefix is empty without signing, but the
# camera's Mach service name (Info.plist) needs it.
XCODE_SETTINGS=(BUNDLE_ID_PREFIX="$PREFIX" DEVELOPMENT_TEAM="$TEAM" TeamIdentifierPrefix="$TEAM." CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=)
command -v xcodegen >/dev/null && xcodegen generate -q >/dev/null

PB=/usr/libexec/PlistBuddy

# The newest installed, unexpired profile for an app id. $1 = bundle id, $2 = dev-id | app-store
find_profile() {
  local best="" best_date="" f appid kind date now
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  for f in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/* "$HOME/Library/MobileDevice/Provisioning Profiles"/*; do
    [ -f "$f" ] || continue
    security cms -D -i "$f" > "$WORK/profile.plist" 2>/dev/null || continue
    appid="$($PB -c 'Print :Entitlements:com.apple.application-identifier' "$WORK/profile.plist" 2>/dev/null ||
             $PB -c 'Print :Entitlements:application-identifier' "$WORK/profile.plist" 2>/dev/null)" || continue
    [ "$appid" = "$TEAM.$1" ] || continue
    if $PB -c 'Print :ProvisionsAllDevices' "$WORK/profile.plist" >/dev/null 2>&1; then kind=dev-id
    elif $PB -c 'Print :ProvisionedDevices' "$WORK/profile.plist" >/dev/null 2>&1; then kind=development
    else kind=app-store; fi
    [ "$kind" = "$2" ] || continue
    date="$(plutil -extract ExpirationDate raw "$WORK/profile.plist")"
    [[ "$date" > "$now" ]] || continue
    if [ -z "$best" ] || [[ "$date" > "$best_date" ]]; then best="$f"; best_date="$date"; fi
  done
  [ -n "$best" ] || fail "No valid $2 provisioning profile for $1. Make one in App Store Connect (Profiles) and install it."
  printf '%s' "$best"
}

# Entitlements for signing: $1 = output file, then key=type:value (type bool, string or array of one string).
entitlements() {
  local out="$1"; shift
  rm -f "$out"
  $PB -c 'Clear dict' "$out" >/dev/null 2>&1 || true
  local kv key type value
  for kv in "$@"; do
    key="${kv%%=*}"; type="${kv#*=}"; value="${type#*:}"; type="${type%%:*}"
    case "$type" in
      bool|string) $PB -c "Add :$key $type $value" "$out" ;;
      array) $PB -c "Add :$key array" -c "Add :$key:0 string $value" "$out" ;;
    esac
  done
}

notarize() { xcrun notarytool submit "$1" "${NOTARY[@]}" --wait --timeout 1h | tail -3; }

ASSETS=()

# --- Mac --------------------------------------------------------------------------------------------------------
if want mac; then
  say "Mac app"
  xcodebuild -project MirrorHowl.xcodeproj -scheme MirrorHowlMac -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$WORK/mac" "${XCODE_SETTINGS[@]}" -quiet build
  app="$WORK/mac/Build/Products/Release/Mirror Howl.app"
  ext="$app/Contents/Library/SystemExtensions/$PREFIX.mirrorhowl.mac.camera.systemextension"
  [ -d "$ext" ] || fail "Camera extension missing: $ext"
  cp "$(find_profile "$PREFIX.mirrorhowl.mac.camera" dev-id)" "$ext/Contents/embedded.provisionprofile"
  cp "$(find_profile "$PREFIX.mirrorhowl.mac" dev-id)" "$app/Contents/embedded.provisionprofile"
  entitlements "$WORK/camera.plist" com.apple.security.app-sandbox=bool:true \
    "com.apple.security.application-groups=array:$TEAM.$PREFIX.mirrorhowl.mac.camera" \
    "com.apple.application-identifier=string:$TEAM.$PREFIX.mirrorhowl.mac.camera" "com.apple.developer.team-identifier=string:$TEAM"
  entitlements "$WORK/mac.plist" com.apple.developer.system-extension.install=bool:true com.apple.security.device.camera=bool:true \
    "com.apple.application-identifier=string:$TEAM.$PREFIX.mirrorhowl.mac" "com.apple.developer.team-identifier=string:$TEAM"
  sign=(codesign --force --options runtime --timestamp --sign "Developer ID Application")
  "${sign[@]}" --entitlements "$WORK/camera.plist" "$ext"
  "${sign[@]}" --entitlements "$WORK/mac.plist" "$app"
  codesign --verify --deep --strict "$app"

  say "Notarizing the Mac app"
  ditto -c -k --keepParent "$app" "$WORK/app.zip"
  notarize "$WORK/app.zip"
  xcrun stapler staple "$app"

  say "Mac disk image"
  dmg="$OUT/Mirror-Howl-$VERSION.dmg"
  mkdir -p "$WORK/dmg" && ditto "$app" "$WORK/dmg/Mirror Howl.app" && ln -s /Applications "$WORK/dmg/Applications"
  rm -f "$dmg"
  hdiutil create -quiet -volname "Mirror Howl $VERSION" -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO "$dmg"
  codesign --sign "Developer ID Application" --timestamp "$dmg"
  notarize "$dmg"
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
  spctl -a -vv -t open --context context:primary-signature "$dmg"
  spctl -a -vv "$app"
  ASSETS+=("$dmg")
fi

# --- iPhone and iPad (sideload) ---------------------------------------------------------------------------------
GROUP="group.$PREFIX.mirrorhowl"
if want ios; then
  say "iPhone and iPad app (sideload)"
  xcodebuild -project MirrorHowl.xcodeproj -scheme MirrorHowl -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$WORK/ios" "${XCODE_SETTINGS[@]}" -quiet build
  ios="$WORK/ios/Build/Products/Release-iphoneos/MirrorHowl.app"
  # Ad-hoc signatures that carry the entitlements, so sideloading tools know the app and its extensions share an App
  # Group. They give it their own group id; the app finds it at run time (SharedSettings.appGroup).
  entitlements "$WORK/group.plist" "com.apple.security.application-groups=array:$GROUP"
  for appex in "$ios"/PlugIns/*.appex; do codesign --force --sign - --entitlements "$WORK/group.plist" "$appex"; done
  codesign --force --sign - --entitlements "$WORK/group.plist" "$ios"
  mkdir -p "$WORK/ipa/Payload" && ditto "$ios" "$WORK/ipa/Payload/MirrorHowl.app"
  ipa="$OUT/Mirror-Howl-$VERSION-sideload.ipa"
  rm -f "$ipa" && (cd "$WORK/ipa" && zip -qry "$ipa" Payload)
  ASSETS+=("$ipa")
fi

# --- TestFlight -------------------------------------------------------------------------------------------------
if [ "$TESTFLIGHT" = 1 ]; then
  # Each upload needs a new build number: the next one after IOS_BUILD_NUMBER, saved and committed after the upload.
  NEXT_BUILD=$((IOS_BUILD + 1))
  say "iPhone and iPad app (TestFlight) $VERSION ($NEXT_BUILD)"
  xcodebuild -project MirrorHowl.xcodeproj -scheme MirrorHowl -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$WORK/store" "${XCODE_SETTINGS[@]}" IOS_BUILD_NUMBER="$NEXT_BUILD" -quiet build
  store="$WORK/store/Build/Products/Release-iphoneos/MirrorHowl.app"
  for target in "PlugIns/MirrorHowlBroadcast.appex:$PREFIX.mirrorhowl.broadcast" "PlugIns/MirrorHowlShare.appex:$PREFIX.mirrorhowl.share" ".:$PREFIX.mirrorhowl"; do
    path="$store/${target%%:*}" id="${target#*:}"
    cp "$(find_profile "$id" app-store)" "$path/embedded.mobileprovision"
    entitlements "$WORK/store.plist" "application-identifier=string:$TEAM.$id" "com.apple.developer.team-identifier=string:$TEAM" \
      "com.apple.security.application-groups=array:$GROUP" get-task-allow=bool:false beta-reports-active=bool:true
    codesign --force --timestamp --sign "Apple Distribution" --entitlements "$WORK/store.plist" "$path"
  done
  mkdir -p "$WORK/store-ipa/Payload" && ditto "$store" "$WORK/store-ipa/Payload/MirrorHowl.app"
  (cd "$WORK/store-ipa" && zip -qry ../MirrorHowl.ipa Payload)
  xcrun altool --validate-app -f "$WORK/MirrorHowl.ipa" -t ios --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID" \
    --p8-file-path "$ASC_KEY_PATH"
  xcrun altool --upload-app -f "$WORK/MirrorHowl.ipa" -t ios --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID" \
    --p8-file-path "$ASC_KEY_PATH"
  sed -i '' "s/^\( *IOS_BUILD_NUMBER: *\)\"[0-9]*\"/\1\"$NEXT_BUILD\"/" project.yml
  git commit -q -m "iPhone and iPad build $NEXT_BUILD" -- project.yml
  echo "Uploaded $VERSION ($NEXT_BUILD) to App Store Connect and committed the build number (push it). It reaches"
  echo "TestFlight after Apple's processing."
fi

# --- Android ----------------------------------------------------------------------------------------------------
if want android; then
  say "Android app"
  [ -f "$HOME/.mirror-howl/keystore.properties" ] || fail "The release key is missing (~/.mirror-howl/keystore.properties)."
  scripts/install-android.sh --release --build-only
  apk="$OUT/Mirror-Howl-$VERSION.apk"
  cp Android/app/build/outputs/apk/release/app-release.apk "$apk"
  ASSETS+=("$apk")
fi

# --- Checksums and upload ---------------------------------------------------------------------------------------
[ ${#ASSETS[@]} -gt 0 ] || { echo "Nothing built."; exit 0; }
say "Checksums"
sums="$OUT/SHA256SUMS.txt"
(cd "$OUT" && shasum -a 256 $(for a in "${ASSETS[@]}"; do basename "$a"; done) > SHA256SUMS.txt)
cat "$sums"

if [ "$UPLOAD" = 1 ]; then
  say "Uploading to $REPO $TAG"
  gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 || fail "No GitHub release $TAG yet. Create it (gh release create $TAG), then run this again."
  gh release upload "$TAG" -R "$REPO" --clobber "${ASSETS[@]}" "$sums"
  echo "https://github.com/$REPO/releases/tag/$TAG"
fi
