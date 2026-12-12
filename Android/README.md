# Mirror Howl for Android

The Android app of Mirror Howl: it pairs with the Mac app, shares the phone's or tablet's screen, lets the Mac (and AI
agents through the Mac's MCP server) tap, swipe and type on it, streams its camera as a Mac webcam, and sends and
receives files. Phones and tablets, Android 10 or later. No developer options or USB debugging needed for using it.

The wire protocol is in [../docs/protocol.md](../docs/protocol.md); what Android adds is in
[../docs/android.md](../docs/android.md).

<p>
  <img src="../docs/images/android-pair.png" width="260" alt="Not paired: Scan QR Code, Macs nearby, Enter a Code">
  <img src="../docs/images/android-app.png" width="260" alt="Paired: the Mac, Start Sharing, Control from the Mac">
  <img src="../docs/images/android-files.png" width="260" alt="Camera and Files: Send to Mac with Files and Photos">
</p>

## Run it yourself

You build the app from source and install it on your own device. No Android Studio needed.

### Requirements

- **JDK 21.** macOS: `brew install openjdk@21`, then
  `export JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home`.
  Linux: `sudo apt install openjdk-21-jdk`.
- **Android SDK command-line tools** with platform 37, build-tools 37 and platform-tools (adb).
  - macOS with Homebrew:

    ```sh
    brew install --cask android-commandlinetools
    export ANDROID_HOME=$HOME/Library/Android/sdk
    sdkmanager --sdk_root=$ANDROID_HOME --licenses
    sdkmanager --sdk_root=$ANDROID_HOME "platform-tools" "platforms;android-37.0" "build-tools;37.0.0"
    ```

  - Anywhere else: download "Command line tools only" from
    [developer.android.com/studio](https://developer.android.com/studio#command-tools), unzip it to
    `$ANDROID_HOME/cmdline-tools/latest`, and run the two `sdkmanager` lines above with
    `$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager`.
- Gradle comes with the project (`./gradlew` downloads the pinned version and checks its checksum).

### The quick way

From the repository root:

```sh
scripts/install-android.sh            # debug build, install on the connected device, open it
scripts/install-android.sh --release  # self-signed release build (smaller, faster)
```

The script checks `JAVA_HOME` and `ANDROID_HOME` (and prints the install commands if something is missing), builds the
APK with the Gradle wrapper, lists the devices adb sees, installs on the one you pick (`--device ID` to choose ahead) and
opens the app. `--build-only` just builds.

### By hand

```sh
cd Android
echo "sdk.dir=$ANDROID_HOME" > local.properties   # once; machine-specific, never committed
./gradlew :app:assembleDebug                      # app/build/outputs/apk/debug/app-debug.apk
./gradlew :app:testDebugUnitTest                  # protocol tests (JVM, no device)
```

**Self-signed release.** Make your own key once, outside the repository, and keep it safe (every update must be signed
with the same key; never commit or share it):

```sh
mkdir -p ~/.mirror-howl && chmod 700 ~/.mirror-howl
keytool -genkeypair -keystore ~/.mirror-howl/mirror-howl-release.jks -alias mirrorhowl -keyalg RSA -keysize 3072 \
  -validity 10000 -dname "CN=Mirror Howl self-built"          # asks for a password
cat > ~/.mirror-howl/keystore.properties <<EOF
storeFile=$HOME/.mirror-howl/mirror-howl-release.jks
storePassword=<your password>
keyAlias=mirrorhowl
keyPassword=<your password>
EOF
chmod 600 ~/.mirror-howl/*
cd Android && ./gradlew :app:assembleRelease      # app/build/outputs/apk/release/app-release.apk
```

The build reads `~/.mirror-howl/keystore.properties` (or `Android/keystore.properties`, which is git-ignored like
`*.jks`). `scripts/install-android.sh --release` makes the key and the file for you the first time. Without a key the
release APK is unsigned and will not install. A debug and a release build are signed differently: uninstall one before
installing the other.

### Installing with adb

**USB.** On the device: Settings, About phone, tap Build number seven times; then Developer options, turn on USB
debugging. Plug it in, accept the prompt, and check `adb devices`.

**Wireless debugging (Android 11+, same Wi-Fi as the computer).**

1. Developer options, Wireless debugging: turn it on, then tap **Pair device with pairing code**.
2. On the computer: `adb pair 192.168.1.23:37099` (the address and port shown under the code), then type the 6-digit
   code.
3. Back on the Wireless debugging screen, note the **IP address and port** (a different port) and run
   `adb connect 192.168.1.23:41235`.
4. `adb devices` lists it; run the install script or `adb install -r app/build/outputs/apk/debug/app-debug.apk`.

If the device drops off later, the port changes: look it up on the Wireless debugging screen again, or on macOS with
`dns-sd -B _adb-tls-connect._tcp local.`, and `adb connect` again. Developer options are only needed to install; you
can turn them off afterwards.

### On the device, once

1. **Pair.** On the Mac open Mirror Howl and click **Pair New Device**. On the device, tap **Scan QR Code** and scan
   the code the Mac shows (the Camera app or Google Lens works too). Or tap the Mac under Macs nearby and check that both
   show the same number, then click Allow on the Mac. **Enter a Code** is the fallback. (No Mac in the list? Both must
   be on the same Wi-Fi; you can also type the Mac's `address:port`.)
2. **Turn on control.** In the app tap **Turn On** under "Control from the Mac" and switch on Mirror Howl. Android
   blocks this for apps installed outside an app store ("Restricted setting"): open **App Info** from the app, tap the
   menu at the top right, choose **Allow restricted settings**, confirm, then switch Mirror Howl on again.
3. **Share the screen.** Tap **Start Sharing** and confirm Android's prompt. Android asks every time; with control on,
   the Mac can start sharing by itself and the app taps Start for you.

Allow notifications when asked: the app shows one while connected so Android keeps the connection alive.

**After an update.** Installing a newer APK by hand (`adb install -r`, the install script, or opening the APK) can turn
Mirror Howl's accessibility service off on some phones. Check that "Control from the Mac" says "On" (the Mac's
Settings, Control shows the phone as **Ready**); if not, repeat step 2.

## What is where

| Path | What |
|------|------|
| `app/src/main/java/.../protocol` | Wire protocol: frames, JSON messages, video config and frames, UDP signing, Android control messages, gesture planning. Plain Kotlin with JVM tests in `app/src/test`. |
| `app/src/main/java/.../net` | The TCP and UDP connection to the Mac, NSD discovery, stored pairing. |
| `app/src/main/java/.../service` | The engine, the foreground service, screen sharing (MediaProjection and MediaCodec), the camera (CameraX and a GL rotator), files (MediaStore), and the accessibility service for control. |
| `app/src/main/java/.../ui` | The Compose screen: phones and tablets, light and dark. |

Logs: `adb logcat -s MirrorConnection VideoEncoder ScreenSharer MirrorEngine ControlService`. The encoder logs frame
rate, encode latency and bit rate every 5 seconds while sharing.

Mirror Howl is licensed under the AGPL-3.0 (see [../LICENSE](../LICENSE)).
