#!/usr/bin/env bash
# Builds the Mirror Howl Android app from source and installs it on a phone or tablet with adb.
#
#   scripts/install-android.sh                 debug build, pick a device, install, launch
#   scripts/install-android.sh --release       self-signed release build (makes a key the first time)
#   scripts/install-android.sh --device ID     use this adb device (see `adb devices`)
#   scripts/install-android.sh --build-only    build the APK, do not install
#
# Needs JDK 21 and the Android SDK command-line tools (no Android Studio). See Android/README.md.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT/Android"
PACKAGE="com.prosamik.mirrorhowl"
VARIANT=debug
DEVICE=""
INSTALL=1

while [ $# -gt 0 ]; do
  case "$1" in
    --release) VARIANT=release ;;
    --device) DEVICE="${2:?--device needs an id}"; shift ;;
    --build-only) INSTALL=0 ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
  shift
done

say() { printf '\n==> %s\n' "$*"; }
fail() { printf '\n%s\n' "$*" >&2; exit 1; }

# --- JDK 21 ---------------------------------------------------------------
java_version() { "$1/bin/java" -version 2>&1 | awk -F'"' '/version/ {print $2}' | cut -d. -f1; }
if [ -z "${JAVA_HOME:-}" ] || [ ! -x "$JAVA_HOME/bin/java" ]; then
  for candidate in \
    "$(/usr/libexec/java_home -v 21 2>/dev/null || true)" \
    /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home \
    /usr/local/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home \
    /usr/lib/jvm/java-21-openjdk-amd64 /usr/lib/jvm/java-21-openjdk; do
    if [ -n "$candidate" ] && [ -x "$candidate/bin/java" ]; then export JAVA_HOME="$candidate"; break; fi
  done
fi
if [ -z "${JAVA_HOME:-}" ] || [ ! -x "$JAVA_HOME/bin/java" ] || [ "$(java_version "$JAVA_HOME")" -lt 17 ]; then
  fail "JDK 21 not found. Install it, then run this again:
  macOS:  brew install openjdk@21
          export JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home
  Linux:  sudo apt install openjdk-21-jdk
          export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64"
fi
echo "JDK: $JAVA_HOME"

# --- Android SDK ----------------------------------------------------------
if [ -z "${ANDROID_HOME:-}" ]; then
  for candidate in "${ANDROID_SDK_ROOT:-}" "$HOME/Library/Android/sdk" "$HOME/Android/Sdk"; do
    if [ -n "$candidate" ] && [ -d "$candidate" ]; then export ANDROID_HOME="$candidate"; break; fi
  done
fi
SDK_HELP="Install the Android SDK command-line tools and the packages this app needs:
  macOS:  brew install --cask android-commandlinetools
          export ANDROID_HOME=\$HOME/Library/Android/sdk
          sdkmanager --sdk_root=\$ANDROID_HOME --licenses
          sdkmanager --sdk_root=\$ANDROID_HOME \"platform-tools\" \"platforms;android-37.0\" \"build-tools;37.0.0\"
  Other:  download \"Command line tools only\" from https://developer.android.com/studio#command-tools,
          unzip it to \$ANDROID_HOME/cmdline-tools/latest, then run the two sdkmanager lines above."
[ -n "${ANDROID_HOME:-}" ] && [ -d "$ANDROID_HOME" ] || fail "Android SDK not found (set ANDROID_HOME). $SDK_HELP"
ls -d "$ANDROID_HOME"/platforms/android-37* >/dev/null 2>&1 || fail "Android SDK platform 37 is missing in $ANDROID_HOME. $SDK_HELP"
ls -d "$ANDROID_HOME"/build-tools/37* >/dev/null 2>&1 || fail "Android build-tools 37 are missing in $ANDROID_HOME. $SDK_HELP"
ADB="$ANDROID_HOME/platform-tools/adb"
if [ "$INSTALL" = 1 ] && [ ! -x "$ADB" ]; then fail "adb is missing (platform-tools). $SDK_HELP"; fi
echo "Android SDK: $ANDROID_HOME"
# Gradle reads the SDK path from local.properties (machine-specific, git-ignored).
[ -f "$PROJECT/local.properties" ] || echo "sdk.dir=$ANDROID_HOME" > "$PROJECT/local.properties"

# --- Release key (self-signed, made once, kept outside the repository) ----
KEY_DIR="$HOME/.mirror-howl"
if [ "$VARIANT" = release ] && [ ! -f "$KEY_DIR/keystore.properties" ] && [ ! -f "$PROJECT/keystore.properties" ]; then
  say "Making your own release key in $KEY_DIR. Keep it: every update must be signed with it."
  mkdir -p "$KEY_DIR" && chmod 700 "$KEY_DIR"
  # openssl, not `tr </dev/urandom | head`: that pipe dies of SIGPIPE under pipefail.
  PASS="$(openssl rand -hex 16)"
  "$JAVA_HOME/bin/keytool" -genkeypair -keystore "$KEY_DIR/mirror-howl-release.jks" -alias mirrorhowl -keyalg RSA -keysize 3072 \
    -validity 10000 -storepass "$PASS" -keypass "$PASS" -dname "CN=Mirror Howl self-built" >/dev/null
  printf 'storeFile=%s\nstorePassword=%s\nkeyAlias=mirrorhowl\nkeyPassword=%s\n' "$KEY_DIR/mirror-howl-release.jks" "$PASS" "$PASS" \
    > "$KEY_DIR/keystore.properties"
  chmod 600 "$KEY_DIR/keystore.properties" "$KEY_DIR/mirror-howl-release.jks"
fi

# --- Build ----------------------------------------------------------------
TASK="assemble$(tr '[:lower:]' '[:upper:]' <<<"${VARIANT:0:1}")${VARIANT:1}"
say "Building the $VARIANT APK"
(cd "$PROJECT" && ./gradlew --quiet ":app:$TASK")
APK="$(ls "$PROJECT"/app/build/outputs/apk/"$VARIANT"/*.apk | head -n 1)"
echo "APK: $APK"
[ "$INSTALL" = 1 ] || exit 0

# --- Pick a device --------------------------------------------------------
if [ -z "$DEVICE" ]; then
  DEVICES=()
  while IFS= read -r line; do DEVICES+=("$line"); done < <("$ADB" devices | awk 'NR > 1 && $2 == "device" {print $1}')
  case "${#DEVICES[@]}" in
    0) fail "No device found. Connect one with USB (USB debugging on) or Wireless debugging (see Android/README.md), then run this again.
Devices adb sees now:
$("$ADB" devices -l | tail -n +2)" ;;
    1) DEVICE="${DEVICES[0]}" ;;
    *)
      echo "Devices:"
      for i in "${!DEVICES[@]}"; do
        echo "  $((i + 1))) ${DEVICES[$i]} $("$ADB" -s "${DEVICES[$i]}" shell getprop ro.product.model 2>/dev/null | tr -d '\r')"
      done
      [ -t 0 ] || fail "Several devices: choose one with --device ID."
      read -r -p "Install on which one? [1-${#DEVICES[@]}] " n
      DEVICE="${DEVICES[$((n - 1))]:-}"
      [ -n "$DEVICE" ] || fail "No such device."
      ;;
  esac
fi

say "Installing on $DEVICE ($("$ADB" -s "$DEVICE" shell getprop ro.product.model | tr -d '\r'))"
if ! "$ADB" -s "$DEVICE" install -r "$APK"; then
  fail "Install failed. If the app was installed before with another key (debug vs release), uninstall it first:
  $ADB -s $DEVICE uninstall $PACKAGE"
fi
"$ADB" -s "$DEVICE" shell am start -n "$PACKAGE/io.github.prosamik.mirrorhowl.ui.MainActivity" >/dev/null

cat <<'EOF'

Installed and opened. On the phone, once:
  1. Pair: on the Mac open Mirror Howl and click Pair New Device, then tap Scan QR Code on the phone (or tap the
     Mac under Macs nearby and check that both show the same number).
  2. Control: tap Turn On in the app and switch on Mirror Howl. If Android says the setting is restricted,
     open App Info, tap the menu at the top right, choose Allow restricted settings, and switch it on again.
  3. Share: tap Start Sharing (Android asks every time; with control on, the Mac can start it by itself).
EOF
