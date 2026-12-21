<p align="center"><img src="docs/images/banner.jpg" alt="Mirror Howl: a brushed-silver howling wolf on a MacBook mirroring an iPhone, linked peer-to-peer to an iPhone and an iPad. Mirror and control your iPhone or iPad from your Mac."></p>

<p align="center">
  <a href="https://github.com/proSamik/mirror-howl/stargazers"><img src="https://img.shields.io/github/stars/proSamik/mirror-howl?style=social&label=Star%20this%20repo" alt="Star this repo on GitHub"></a>
  &nbsp;
  <img src="https://visitor-badge.laobi.icu/badge?page_id=proSamik.device-mirroring&left_text=Page%20views" alt="Page views">
  &nbsp;
  <a href="https://github.com/sponsors/prosamik"><img src="https://img.shields.io/badge/Sponsor-%E2%9D%A4-db61a2?logo=githubsponsors&logoColor=white" alt="Sponsor on GitHub"></a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-iOS%20%7C%20iPadOS%20%7C%20Android%20%7C%20macOS-000000" alt="Platforms: iOS, iPadOS, Android, macOS">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/MCP-server-6741d9" alt="Built-in MCP server">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-blue" alt="License: AGPL-3.0"></a>
</p>

# Mirror Howl

**A better alternative to iPhone Mirroring.**

Share and control your iPhone, iPad or Android phone or tablet screen from your Mac: by hand with the mouse and
keyboard, or through AI agents with the MCP server built into the Mac app. It works like Apple's iPhone Mirroring (a
Mac window you click and type into), but also for iPad and Android, and agents can use it too. There is no camera
limit: the device camera keeps working while you mirror, you control it from the Mac (lens, zoom, focus, exposure and
more), and it can be your Mac webcam in any app. On Android you don't need Developer Mode, USB debugging or adb:
control goes through Mirror Howl's own accessibility service (iPhone and iPad control needs Developer Mode: see
[Set up fast touch](#set-up-fast-touch-iphone-and-ipad)). iPhone and iPad connect over a direct peer-to-peer Wi-Fi
link (like AirDrop); Android connects over your Wi-Fi network.

> **Try it on iPhone or iPad with TestFlight:** <https://testflight.apple.com/join/3zDd4t7f>
>
> 1. Install [TestFlight](https://apps.apple.com/app/testflight/id899247664) from the App Store.
> 2. Open the link on the iPhone or iPad, tap **Accept**, then **Install**.
> 3. On the Mac, install `Mirror-Howl-<version>.dmg` from the [latest release](https://github.com/proSamik/mirror-howl/releases/latest), open it and pair.
>
> Android: install the `.apk` from the same release.

> Want to live-stream from an iPad Pro with your Mac screen? See [Panda Stream](https://github.com/proSamik/panda-stream).

**Supported:** a Mac (macOS 26 or later) with any of these:

- iPhone (iOS 26 or later) and iPad (iPadOS 26 or later). Mirroring, the camera, the Mac webcam and files work
  without Developer Mode. Only control from the Mac (fast touch: taps, swipes, typing) and the agent tools need
  iOS/iPadOS 27 with **Developer Mode turned on**. See [Set up fast touch](#set-up-fast-touch-iphone-and-ipad).
- Android phones and tablets (Android 10 or later): mirroring, control through the app's accessibility service
  (touch, gestures, Home, Back, Recents and typing), camera, files and the agent tools. No Developer Mode, USB
  debugging or adb; a sideloaded APK may need **Allow restricted settings** once before the accessibility service
  can be turned on. See [Android](#android).

### Mirror Howl vs iPhone Mirroring

| | Apple iPhone Mirroring | Mirror Howl |
| --- | --- | --- |
| Mirror and control from a Mac window | iPhone | iPhone, iPad and Android |
| Device sound on the Mac | iPhone | iPhone, iPad and Android (apps that allow capture) |
| Device camera while mirrored | No ("Access to the iPhone camera and mic is not available in iPhone Mirroring", [Apple](https://support.apple.com/en-us/120421)) | Yes: controlled from the Mac, and usable as a Mac webcam (Mirror Howl Camera) |
| AI agents | No | Yes, a built-in MCP server |
| Android Developer Mode needed | Not supported | No (accessibility service) |
| iOS/iPadOS Developer Mode needed | No | For fast touch and the agent tools, yes (iOS/iPadOS 27; [set up](#set-up-fast-touch-iphone-and-ipad)); mirroring alone works without it |

This is an open-source project. Every [release](https://github.com/proSamik/mirror-howl/releases/latest) has ready
files: the Mac app (a notarized DMG), the Android app (APK) and an iPhone and iPad app to sideload (IPA). On iPhone and
iPad you can also join the [TestFlight public beta](https://testflight.apple.com/join/3zDd4t7f). See [Install](#install).
Or build everything from source with Xcode: see [Run it yourself](#run-it-yourself).

## File sharing

- **Mac to and from iPhone, iPad and Android.** Drop files on a device's window on the Mac; on a device, use Files or
  Photos in the app, or **Share, Mirror Howl** from any app.
- **To another device.** When other devices are around, a **Send to** list opens with the Mac checked, every time
  (never the device you sent to last), and the other devices connected to the Mac listed too. The button names where
  it goes ("Send to realme") and nothing is sent until you tap it; then you see "Sent to realme". With only the Mac
  around, files go straight to the Mac.
- **Through the Mac, or directly.** While the Mac app runs, files go to the other device through the Mac (it keeps no
  copy). When the Mac is off or away, paired devices send to each other directly on the local network, shown as
  "realme (direct)"; iPhone and iPad can reach each other over peer-to-peer Wi-Fi without a router. An iPhone or iPad
  takes files directly only while Mirror Howl is open on it ("Open Mirror Howl on iPad to receive"). Two devices can
  link directly once each has connected to the Mac after the other was paired; direct links are encrypted.
- **Links and text.** Share a page from Safari or Chrome, or some text, with **Share, Mirror Howl**: it goes the same
  ways. The Mac opens web links in the browser and puts text on the clipboard; iPhone and iPad open links while the
  app is in front. Each keeps a Received list with Open or Copy.
- **Notifications on Android.** While the app is in the background, Android shows a notification for every file, photo,
  link or text it receives.
- **When the iPhone or iPad app is closed.** A paired iPhone or iPad whose app is not open still shows in **Send to**,
  with "Open Mirror Howl on iPhone to receive". The Mac holds what you send it for up to 10 minutes (files stream from
  the sender once the app opens, so the sender waits; nothing is saved on the Mac) and delivers it as soon as Mirror
  Howl opens there. After 10 minutes the sender sees "iPhone isn't open. Ask them to open Mirror Howl, then send again."
- **Notifications on iPhone and iPad.** There is no server and no push, so iPhone and iPad notify only where iOS lets
  Mirror Howl run:
  - **App just left (about 30 seconds), or a file still arriving:** a notification, "realme sent you a photo", with
    **Open** (files and links) or **Copy** (text); a tap opens the app on that item in Received.
  - **App suspended while the screen is shared:** the broadcast extension shows "realme sent you a photo. Open Mirror
    Howl to receive it."; it arrives when you open the app.
  - **App suspended and not sharing:** no notification is possible. The item waits on the Mac (up to 10 minutes) and
    arrives when you open Mirror Howl.
  - **App in front:** no notification; the item shows in Files, Received.

  The app asks to allow notifications the first time it opens (later, use Allow Notifications in Files); without
  them everything still arrives.
- **Where files land.** Mac: `~/Downloads/Mirror Howl` (the app's Received list shows them, with Show in Finder).
  iPhone and iPad: the Files app, On My iPhone/iPad, Mirror Howl, Received. Android: Downloads, Mirror Howl (the app's
  Received list).

Details: [docs/file-sharing.md](docs/file-sharing.md).

## Screenshots

<table>
  <tr>
    <td align="center" valign="top"><img src="docs/images/mac-device-list.png" height="360" alt="The Mac device list: paired devices as cards, two per row, with their state, Webcam, Stop Sharing, Open and Forget, then received files and devices available nearby"><br><sub>Mac: the device list</sub></td>
    <td align="center" valign="top"><img src="docs/images/mac-pair.png" height="360" alt="Pair New Device on the Mac with demo data: steps, a QR code and the 6-digit code for a Mac named Studio Mac"><br><sub>Mac: Pair New Device</sub></td>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/images/iphone-app.png" height="360" alt="The Mirror Howl app on iPhone: the paired Mac, Start Sharing, camera and files"><br><sub>iPhone app</sub></td>
    <td align="center" valign="top"><img src="docs/images/ipad-app.png" height="360" alt="The Mirror Howl app on iPad while it shares: the paired Mac (name blurred), Stop Sharing, camera and files"><br><sub>iPad app</sub></td>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/images/mac-iphone-window.png" height="360" alt="The iPhone mirrored on the Mac: a window shaped like the iPhone, with the Dynamic Island and a slim black bezel"><br><sub>iPhone mirrored</sub></td>
    <td align="center" valign="top"><img src="docs/images/mac-ipad-window.png" height="360" alt="The iPad mirrored on the Mac with the toolbar shown: Home, App Switcher, Spotlight, Rotate, Screenshot, Screen or Camera, and more"><br><sub>iPad mirrored, toolbar shown</sub></td>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/images/mac-ipad-portrait.png" height="360" alt="The iPad in portrait on the Mac, Calculator open, with the toolbar shown"><br><sub>iPad in portrait, toolbar shown</sub></td>
    <td align="center" valign="top"><img src="docs/images/mac-settings-devices.png" height="360" alt="Mac Settings, Devices: paired devices, connection Direct (peer-to-peer), start sharing automatically"><br><sub>Settings: Devices</sub></td>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/images/mac-settings-control.png" height="360" alt="Mac Settings, Control: each device with its control method and a Ready status, details behind the info button"><br><sub>Settings: Control</sub></td>
    <td align="center" valign="top"><img src="docs/images/mac-settings-camera.png" height="360" alt="Mac Settings, Mac Camera: use the iPhone or iPad as a Mac camera, the camera extension's state and the device it shows"><br><sub>Settings: Mac Camera (webcam)</sub></td>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/images/android-pair.png" height="360" alt="The Android app, not paired: Scan QR Code, Macs nearby, Enter a Code"><br><sub>Android: pairing</sub></td>
    <td align="center" valign="top"><img src="docs/images/android-app.png" height="360" alt="The Android app, paired: the Mac, Start Sharing, control from the Mac"><br><sub>Android app</sub></td>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/images/android-files.png" height="360" alt="The Android app: camera and files, Send to Mac with Files and Photos"><br><sub>Android: camera and files</sub></td>
    <td align="center" valign="top"><img src="docs/images/mac-settings-agent.png" height="360" alt="Mac Settings, Agent: the MCP server and Connect AI Tools with Claude Code connected, and Codex, Claude Desktop, Cursor and VS Code with their logos and Connect buttons"><br><sub>Settings: Agent (Connect AI Tools)</sub></td>
  </tr>
</table>

<p align="center"><sub>Move the pointer to the top of a device window for the toolbar; each button shows its name and shortcut. The
window turns with the device. Real screenshots from an iPad Pro 11-inch (M4), an iPhone 16, a realme narzo N53 and a
MacBook Air, light mode where possible. The Mac's name is blurred in the iPhone and iPad apps; Pair New Device shows demo data
(a Debug build launched with `-DMDemoPairing YES`), so its QR code holds no real name or address.</sub></p>

## What it does

- **Live mirror.** Each device gets its own window, shaped like the device: its real screen corners, a rim (a slim
  black bezel on iPad), the camera dot or Dynamic Island, at real size (1 Mac point per device point, or the largest
  that fits). Several devices can be connected at once. Move the pointer to the top of a window for Home Screen
  (⌃⌘H), App Switcher (⌃⌘A), Spotlight (⌃⌘K), Rotate (⌃⌘R), Screenshot (⌃⌘S), Record, Sound, the Screen/Camera
  switch (⌃⌘C) and a "…" menu; each button shows its name and shortcut on hover. Control-Command keeps clear of the Mac's own shortcuts
  (⌘S, ⌘R, ⌘H, ⌘1 and ⌃⌘F, ⌃⌘Q, ⌃⌘D, ⌃⌘Space stay with macOS and your apps).
- **Device sound.** While a device shares its screen, what plays on it (videos, music, games) plays on the Mac, like
  iPhone Mirroring. The speaker button in each window turns it on or off. See [Sound](#sound).
- **Device list.** With no device open, the main window lists every paired device (state, Webcam, Forget, and Start
  Sharing, which opens the device's window once its first picture arrives; while it shares, Stop Sharing and Open;
  Open also shows while only the camera streams) and, under Available, the devices nearby with the app open, each with Pair. The menu bar icon
  lists them too.
- **Names and appearance.** Devices with the same name are told apart by model (or a short id); right-click a device
  in the list to rename it. Settings, Devices, Appearance: System, Light or Dark.
- **Pairing.** Scan the QR code the Mac shows, or pick the Mac on the device (or the device on the Mac) and check that
  both show the same number, like Bluetooth. A 6-digit code is the fallback.
- **Control from the Mac.** Click to tap, drag to swipe, hold to long press, type on the Mac keyboard. With fast touch
  a tap reaches the device in about 30 ms.
- **Start sharing in one tap.** The Mac starts the screen broadcast by itself once, when a device first connects
  (Settings: Start sharing when a device first connects), or from Start Sharing on the Mac or in the device app: iOS
  always shows its sharing sheet, and the Mac taps its Start Sharing with fast touch.
- **Camera.** Front, back wide, ultra wide and telephoto; zoom; Cinematic (background blur) with a blur slider; Center
  Stage; focus and exposure by clicking the picture; manual ISO, shutter, focus and white balance; HDR, resolution,
  frame rate, stabilization; Video Effects; presets; Mac preview tools (grid, histogram, zebra, focus peaking).
  Only what the active camera supports is shown.
- **Mac webcam.** "Mirror Howl Camera" in FaceTime, Zoom, OBS, browsers and other apps (720p or 1080p).
- **Files, screenshots and clipboard.** Drop files on a device window to send them. Send files and photos from the
  device app, drop them on it (iPad), or use Share, Mirror Howl in Photos, Files and any app, to the Mac or to another
  paired device (through the Mac, or directly when the Mac is off; see [File sharing](#file-sharing)). Screenshots go to your Mac's screenshot folder. Send the Mac clipboard to the device and back.
- **Recording.** Record a device's screen from its window (Record, or ⇧⌘R) to `~/Movies/Mirror Howl`: **Clean** keeps
  the device's own video without re-encoding, **Demo** shows it in the device frame with your taps and an optional
  voice-over. The device's sound can be included. See [Recording](#recording).
- **AI agents.** A built-in MCP server lets agents take screenshots, read the text on the screen, tap (by position
  or text), swipe, type, open apps, use the clipboard and system navigation, rotate, control the camera when asked,
  record the screen and send files.

## Set up fast touch (iPhone and iPad)

Fast touch is how the Mac controls an iPhone or iPad: clicks, swipes and typing in the device window, and the AI agent
tools. It needs iOS or iPadOS 27 and Developer Mode. Mirroring, the camera, the Mac webcam and files work without
Developer Mode. Android needs none of this: see [Android](#android).

1. **Connect with a cable once and trust.** Connect the iPhone or iPad to the Mac with a cable, unlock it and tap
   **Trust**, then enter the passcode. This pairs the device with the Mac; the Developer Mode switch only appears in
   Settings after it.
2. **Turn on Developer Mode.** On the device, open Settings, Privacy & Security, Developer Mode and turn it on.
3. **Restart.** Tap **Restart** in the alert.
4. **Enable.** After the restart, confirm the alert that asks to turn on Developer Mode: swipe up, tap **Enable** and
   enter the passcode.
5. **Check it.** Open Mirror Howl on the device and on the Mac. In the Mac app, Settings, Control shows the device as
   **Ready**. Click once in the device window: the tap reaches the device.

Steps from Apple's [Enabling Developer Mode on a device](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device).
The cable is only needed once; after that fast touch works over Wi-Fi.
Keep Developer Mode on: if it is turned off, the Mac still mirrors the device but cannot control it.

**If it is not Ready:**

- **No Developer Mode switch in Settings, Privacy & Security.** It only appears after the device has been connected
  to a Mac once. Connect it with the cable, tap Trust, then look again.
- **The device is not trusted.** Connect it with the cable again, unlock it and tap Trust when it asks. If it never
  asks, reset it in Settings, General, Transfer or Reset, Reset, Reset Location & Privacy, then connect again.
- **Older iOS.** Fast touch needs iOS or iPadOS 27; on iOS 26 the Mac mirrors but cannot control.
- **Still not ready.** Click the info button next to the device in Settings, Control to see why, then **Retry Fast
  Touch**.

## How it works

![Architecture: the iPhone, iPad or Android device, the Mac app and the other apps on the Mac](docs/images/architecture.png)

<sub>Source: [docs/images/architecture.excalidraw](docs/images/architecture.excalidraw). Edit it in
[VS Code online](https://github.dev/proSamik/mirror-howl/blob/main/docs/images/architecture.excalidraw) (with the
Excalidraw extension) or at [excalidraw.com](https://excalidraw.com).</sub>

1. **The device app (MirrorHowl, shown as Mirror Howl)** finds the Mac with Bonjour and pairs (QR code, approval with
   a matching number, or a 6-digit code). It has the Start Sharing and Stop Sharing button, streams the camera on
   request, and sends and receives files.
2. **The broadcast extension (MirrorHowlBroadcast)** encodes every screen frame at the size iOS gives it (HEVC, or
   H.264 when HEVC can't start; low-latency, adaptive bit rate) and sends it straight to the Mac. When the screen stops
   changing it sends the last frame once more as a sharp keyframe, so a still screen never stays blurry.
3. **The share extension (MirrorHowlShare)**: Share, Mirror Howl in Photos, Files or any app. It reads the pairing
   from the App Group and sends the items over its own short connection, so it works whether the app is open or not.
4. **The direct link.** The device connects to the Mac over peer-to-peer Wi-Fi (AWDL, the link AirDrop and Continuity
   use), not through your Wi-Fi router. Video goes over UDP on that link (signed datagrams, a fresh keyframe when one
   is lost), with TCP for control and as the fallback. Measured glass-to-glass latency while swiping non-stop: about
   18 ms median (24 ms p95) on iPad and about 21 ms median (29 ms p95) on iPhone. If the direct link is not
   ready in 3 seconds, the device connects through the router and tries the direct link again every minute.
   Settings, Connection: **Direct** (default) or **Router**. When the Mac app quits or relaunches, the iPhone, iPad
   and Android apps notice within a few seconds (the Mac pings every 2 seconds) and connect again by themselves; a
   screen broadcast that is running keeps trying for 30 seconds and carries on. On iPhone and iPad the Mac's row says
   "Paired, connecting…" meanwhile. If the Mac is still away after 15 seconds, it says "Paired, Mac not found" and a
   message says what to do (open Mirror Howl on the Mac, wake it, same Wi-Fi), with Try Again. Only when iOS reports
   that Local Network is off for Mirror Howl does the message ask you to turn it on, with Open Settings.
5. **The Mac app (Mirror Howl)** decodes the video in hardware and shows the newest frame at once, lists the devices
   with one window per device, and runs the MCP server on `127.0.0.1:48300`.
6. **Fast touch (built in)**: the Mac app sends touches, buttons and keys through iOS 27's CoreDevice HID service, over
   the tunnel macOS already keeps to paired devices. Over the same tunnel it uses CoreDevice's other developer
   services to open and list apps, take screenshots, read and set the clipboard, read the lock state and the
   orientation, and rotate. See [docs/coredevice-hid.md](docs/coredevice-hid.md).
7. **The Mac camera extension (MirrorHowlCamera)**: a Core Media IO camera extension inside the Mac app.
8. **Android (Mirror Howl for Android)**: the same protocol and the same Mac app. The phone shares its screen with
   MediaProjection over the Wi-Fi router (Android has no AWDL), streams its camera with CameraX and sends and receives
   files. With no CoreDevice on Android, control goes over the app's own connection: the Mac sends touches, gestures,
   Home, Back, Recents, text and opening apps (messages `0x60` to `0x67`, [docs/android.md](docs/android.md)), and
   the app's accessibility service, turned on once on the phone, carries them out.

### Direct link vs router

Mirror Howl sends the screen over a direct peer-to-peer Wi-Fi link (AWDL, the link AirDrop uses). Most screen
sharing tools go through your Wi-Fi router instead, so every frame crosses the air twice and waits in the router's queue
behind other traffic. Measured on the same devices and network, 40 seconds of non-stop swiping, glass-to-glass (direct
measured again for this release; router from the earlier measurement):

| Device | Direct, typical (p50) | Direct, worst 5% (p95) | Router, typical (p50) | Router, worst 5% (p95) |
|---|---|---|---|---|
| iPad Pro 11-inch (M4) | 18 ms | 24 ms | 24 ms | 98 ms |
| iPhone 16 | 21 ms | 29 ms | 34 ms | 110 ms |

Through the router the typical delay is about 1.5 times higher and the worst frames are about 4 times later, which
shows as stutter while scrolling. The router is still the fallback when the direct link is not ready.

Android has no AWDL, so an Android phone or tablet always streams through the Wi-Fi router. A realme narzo N53 with
Android 15 measured about 16 ms typical and about 60 ms worst 5% over UDP (5-second windows: 11 to 18 ms and 51 to
98 ms). USB is only used to install the Android app, never for video.

![Network paths: iPhone or iPad direct over peer-to-peer Wi-Fi, the same through the router, and Android always through the router, with measured latency](docs/images/network-paths.png)

<sub>Source: [docs/images/network-paths.excalidraw](docs/images/network-paths.excalidraw). Edit it in
[VS Code online](https://github.dev/proSamik/mirror-howl/blob/main/docs/images/network-paths.excalidraw).</sub>

### The video path

Every screen frame goes from ReplayKit to the hardware encoder, is split into signed datagrams and crosses the direct
peer-to-peer link. The Mac checks each signature, decodes in hardware and shows the newest frame at once. Lost data is
answered with a fresh keyframe, and the bit rate follows the loss the Mac reports every second.

On Android, MediaProjection mirrors the screen into an OpenGL renderer that draws the last frame again 4 times a
second while the screen is still, and MediaCodec encodes it in HEVC or H.264. The same signed UDP datagrams then go
through the Wi-Fi router to the same Mac receiver, with the same keyframe requests and bit rate feedback.

![Video path: iPhone or iPad (ReplayKit, encoder, signed UDP over AWDL) and Android (MediaProjection, OpenGL renderer, MediaCodec, signed UDP through the router) into the same Mac receiver, hardware decode and newest frame](docs/images/video-path.png)

<sub>Source: [docs/images/video-path.excalidraw](docs/images/video-path.excalidraw). Edit it in
[VS Code online](https://github.dev/proSamik/mirror-howl/blob/main/docs/images/video-path.excalidraw).</sub>

### The control path

Clicks and keys in a device window, and the tools an agent calls, go to one place per device. Touches, buttons and
typing go through fast touch; apps, screenshots, the clipboard, the lock state and rotation through the other CoreDevice
services on the same tunnel. Agents read the screen with text recognition (Vision) on the newest picture (a CoreDevice
screenshot when the stream is paused); if Vision's text reader breaks in a long-running app, a read is tried again
on the CPU and then in a fresh helper process, and while that helper still prepares Vision's model (which can take
minutes the first time) Vision's fast reader answers, so it recovers without a restart. To start sharing, the device app opens its sharing sheet (asked by the Mac, or
when you tap Start Sharing in it) and tells the Mac where the sheet is; the Mac taps its Start Sharing with fast touch,
where text recognition found it the first time on that model.

![Control path: you and AI agents, the input router, fast touch and the CoreDevice services, and Start Sharing](docs/images/control-path.png)

<sub>Source: [docs/images/control-path.excalidraw](docs/images/control-path.excalidraw). Edit it in
[VS Code online](https://github.dev/proSamik/mirror-howl/blob/main/docs/images/control-path.excalidraw).</sub>

The shared code (wire protocol, pairing, files, coordinate mapping, gestures, camera control, the MCP JSON-RPC handling
the CoreDevice protocol and the text recognition for agents) lives in the `MirrorHowlKit` Swift package and has unit tests.

See [docs/protocol.md](docs/protocol.md) for the wire protocol and [docs/mcp-tools.md](docs/mcp-tools.md) for the tools.

## Install

Every [release](https://github.com/proSamik/mirror-howl/releases/latest) carries files you can install directly,
with their SHA-256 checksums in `SHA256SUMS.txt`:

| Device | File | How |
| --- | --- | --- |
| Mac (macOS 26 or later) | `Mirror-Howl-<version>.dmg` | Open it and drag Mirror Howl to Applications. Signed with Developer ID and notarized by Apple. |
| iPhone or iPad (iOS or iPadOS 26 or later) | `Mirror-Howl-<version>-sideload.ipa` | Sideload it with your own Apple ID (below). |
| Android 10 or later | `Mirror-Howl-<version>.apk` | Open it on the phone and allow installing from your browser or file manager. |

Latest: [Mac](https://github.com/proSamik/mirror-howl/releases/download/v0.5.1/Mirror-Howl-0.5.1.dmg),
[iPhone and iPad](https://github.com/proSamik/mirror-howl/releases/download/v0.5.1/Mirror-Howl-0.5.1-sideload.ipa),
[Android](https://github.com/proSamik/mirror-howl/releases/download/v0.5.1/Mirror-Howl-0.5.1.apk),
[checksums](https://github.com/proSamik/mirror-howl/releases/download/v0.5.1/SHA256SUMS.txt).

**Mac.** Keep the app in the Applications folder: the Mirror Howl Camera (the webcam) installs only from there. The
first time you turn the camera on, approve it in System Settings, General, Login Items & Extensions, Camera Extensions.

**iPhone and iPad (TestFlight).** Join the public beta: [testflight.apple.com/join/3zDd4t7f](https://testflight.apple.com/join/3zDd4t7f)
(install TestFlight from the App Store first). TestFlight builds expire after 90 days; new ones replace them.

**iPhone and iPad (sideloading).** Apple only lets you install an app outside the App Store if it is signed for you.
Tools such as [AltStore](https://altstore.io) or [Sideloadly](https://sideloadly.io) re-sign the `.ipa` with your own
Apple ID and install it:

1. Download `Mirror-Howl-<version>-sideload.ipa` on your Mac or PC.
2. Open it in AltStore (My Apps, +) or Sideloadly (drag it in, enter your Apple ID) with the device connected.
3. On the device: with a free Apple ID, trust yourself in Settings, General, VPN & Device Management. For fast touch
   and the agent tools, turn on Developer Mode (Settings, Privacy & Security, Developer Mode; the device restarts):
   see [Set up fast touch](#set-up-fast-touch-iphone-and-ipad).
4. Open Mirror Howl and pair it with the Mac (step 4 under Run it yourself).

- **Free Apple ID: refresh every 7 days.** Apps signed with a free Apple ID stop opening after 7 days. Refresh before
  then: AltStore refreshes on its own while AltServer runs on the same Wi-Fi, Sideloadly can refresh automatically, or
  install the file again. A paid developer account signs for a year.
- A free Apple ID can have 3 sideloaded apps at a time and register 10 app IDs a week. Mirror Howl uses 3 app IDs: the
  app, its screen broadcast extension and its Share extension.
- The tools give the app and its extensions new bundle and App Group ids. Since 0.4.0 the app finds the App Group it
  was signed with at run time, so Start Sharing (the broadcast extension) and Share to Mac keep working after
  re-signing. Tested with a re-signed copy using a different App Group; if a sideloading tool drops the App Group
  entirely, screen sharing cannot read the pairing and says so: please open an issue then.
- The iPhone background camera needs an entitlement Apple grants per team, so it is off in this build (the iPad does not
  need it).

**Android.** Open the `.apk` on the phone (allow installing unknown apps for your browser or file manager when asked),
then follow [Android](#android) to pair and turn on control. To update, open the newer `.apk` the same way; afterwards
check that control is still on (see [Android](#android)).

**Updating from 0.3 or earlier.** From 0.4.0 the apps use new ids (Mac `com.prosamik.mirrorhowl.mac`, iPhone and iPad
`com.prosamik.mirrorhowl`, Android `com.prosamik.mirrorhowl`), so they install as new apps:

- Mac: install the new app over the old one in Applications. It copies the old app's settings at first launch: paired
  devices, the MCP token (connected AI tools keep working), the Mac's identity and settings. macOS lets only the old
  app remove its Mirror Howl Camera, so before updating open the old app's Settings, Mac Camera and click Uninstall.
  If you already updated and two Mirror Howl Cameras show, open the old version once (from its release) under another
  name in Applications, click Uninstall there, then delete it. Then click Install Camera Extension in the new app.
- iPhone, iPad and Android: install the new app, pair it again once, then delete the old one (Android must uninstall
  the old app itself, which a different id cannot update).

Building from source works as before: see below.

## Run it yourself

You need a Mac with Xcode 26 or later, an iPhone or iPad with iOS or iPadOS 26 or later (27 for fast touch), Wi-Fi
turned on on both (the mirror uses a direct peer-to-peer link, like AirDrop), and an Apple ID signed in to Xcode. Keep
both on the same Wi-Fi network as well: pairing over the network and fast touch use it.

### The quick way: three scripts

```sh
git clone https://github.com/proSamik/mirror-howl.git
cd mirror-howl
scripts/setup.sh          # checks Xcode and xcodegen, asks your Team ID and bundle ID prefix, generates the project
scripts/install-mac.sh    # builds the Mac app (Release) and installs it as /Applications/Mirror Howl.app, then opens it
scripts/install-ios.sh    # lists the iPhones and iPads it can see
scripts/install-ios.sh <UDID>   # or: scripts/install-ios.sh all
```

- `setup.sh` writes `Config/Signing.local.xcconfig` (git-ignored) from the example: your Team ID is in Xcode,
  Settings, Accounts; the prefix is your own reverse DNS, for example `com.yourname`.
- `install-mac.sh` keeps exactly one copy: it replaces `/Applications/Mirror Howl.app`, deletes the build folder and
  makes macOS forget other copies, so the camera extension and Spotlight always find the right one.
- `install-ios.sh` installs and opens the app with `devicectl`. The first time, connect the device by cable and trust
  this Mac, turn on Developer Mode (Settings, Privacy & Security, Developer Mode; the device restarts), and with a free
  account trust yourself on the device (Settings, General, VPN & Device Management).

Then pair (step 4 below). The numbered steps below do the same by hand in Xcode.

### Android

Build and install the Android app with `scripts/install-android.sh` (JDK 21 and the Android SDK command-line tools; no
Android Studio): see [Android/README.md](Android/README.md). Then pair it like an iPhone (QR code, the Mac in the list
with matching numbers, or a code). To control the phone from the Mac, turn on Mirror Howl in the phone's Settings,
Accessibility, once: taps, swipes, long presses, typing, Home, Back and Recents then work from the Mac window and for
agents, and Start Sharing from the Mac taps Android's consent for you. Rotate (the strip button, ⌃⌘R) turns the phone's
screen once you tap **Allow Rotation** in the app and switch on Modify system settings for Mirror Howl: the app turns
auto-rotate off while the Mac holds the screen sideways and gives your setting back when it turns back to portrait.

Updating the app by hand (opening a newer APK, or `adb install -r`) can turn Mirror Howl's accessibility service off on
some phones. After an update, check that Settings, Accessibility, Mirror Howl is still on: the app's **Control from the
Mac** card says "On", and the Mac's Settings, Control shows the phone as **Ready** (else **Off**). If it is off, tap
**Turn On** on that card and switch Mirror Howl on again.

### 1. Get the code and generate the project

```sh
git clone https://github.com/proSamik/mirror-howl.git
cd mirror-howl
brew install xcodegen          # if you do not have it
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
```

Edit `Config/Signing.local.xcconfig`: set `DEVELOPMENT_TEAM` to your Team ID and `BUNDLE_ID_PREFIX` to your own
reverse-DNS prefix (for example `com.yourname`). This file is git-ignored. Then:

```sh
xcodegen generate
open MirrorHowl.xcodeproj
```

### 2. Build the Mac app

Pick the **MirrorHowlMac** scheme and **My Mac**, then Run. Allow Local Network access when macOS asks. The app opens
like any other; to lock the mirror window behind Touch ID or your Mac login, turn on Settings (⌘,), Devices, Require
Touch ID to open.

The Mac app is **not sandboxed**: it talks to the system's device pairing service, reads the socket table to find a
device's tunnel and writes to your screenshot folder, which the App Sandbox does not allow. It keeps the Hardened
Runtime.

### 3. Build the device app

On the iPhone or iPad, turn on Developer Mode (Settings, Privacy & Security, Developer Mode) and connect it to the Mac
by cable once. Pick the **MirrorHowl** scheme and your device, then Run. With a free account, trust yourself on the
device: Settings, General, VPN & Device Management.

### 4. Pair

<p align="center"><img src="docs/images/mac-pair.png" width="460" alt="Pair New Device on the Mac: a QR code, the 6-digit code and the devices nearby"></p>

The Mac window shows Pair New Device with a QR code (later: Device, Pair New Device, ⇧⌘P). Any of these pairs:

- **Scan the QR code** with the device's Camera app (tap the Mirror Howl banner) or with Scan QR Code in the app,
  then tap Pair.
- **Pick the Mac** in the app (Macs nearby). Both screens show the same 6-digit number; click **Allow** on the Mac.
- **Pick the device** on the Mac (Available, Pair). Both show the same number; tap **Allow** on the device.
- **Enter a Code** in the app: the code under the QR code (or click Copy on the Mac and Paste on the device).

Allow Local Network access on both when asked. Pairing happens once per device. After that the device connects by
itself when the app is open; click Start Sharing in the device list: its window opens with the first picture (later,
Open or the device's card).

### 5. Fast touch

Nothing to install: the Mac app starts fast touch by itself for each device that connects. Each device needs
iOS/iPadOS 27, Developer Mode, and to be paired with this Mac (connecting it once by cable and trusting the Mac does
that). Settings, Control shows each device's state: Ready, or Not ready and why. Step by step:
[Set up fast touch](#set-up-fast-touch-iphone-and-ipad).

### 6. Share the screen

The Mac starts sharing by itself once each time it opens, the first time the device app connects (Settings, Devices,
Start sharing when a device first connects). After that, and whenever you stopped sharing (it stays stopped across
reconnects and restarts until you start it again), click **Start Sharing** in the device list or the window. On the device, tap **Start Sharing** in Mirror Howl: iOS
shows its sharing sheet, and with fast touch the Mac taps its Start Sharing for you (without fast touch, tap it). Stop it from the Mac, with **Stop Sharing** in the device app, from Control Center, or from the status
pill.

### 7. Use the device as a Mac camera (optional)

1. Move Mirror Howl to the Applications folder (macOS only installs system extensions from there).
2. Settings, Mac Camera, **Install Camera Extension**.
3. Approve it in System Settings, General, Login Items & Extensions, Camera Extensions.
4. In any app, pick "Mirror Howl Camera". When an app starts using it, the device's front camera turns on; it
   turns off 10 seconds after the last app stops. With no picture, it shows "Turn on the camera in Mirror Howl".

The webcam picture is never mirrored (video apps mirror their own self view). To remove it, click **Uninstall** in the
same place, or remove it in System Settings, Camera Extensions. Installing needs a paid developer account (the System
Extension capability).

### 8. Connect an agent

Settings (⌘,), Agent lists Claude Code, Codex, Claude Desktop, Cursor and VS Code, each with its state: Connected,
Not connected or Not installed. Click **Connect** and the tool is set up:

- **Claude Code**: through its own CLI, `claude mcp add --transport http --scope user mirror-howl ...` (all projects).
- **Codex**: a `[mcp_servers.mirror-howl]` table in `~/.codex/config.toml`.
- **Claude Desktop**: an entry in `claude_desktop_config.json` that starts the `mcp-remote` bridge with `npx` (Claude
  Desktop only starts local servers as commands; it needs Node.js). Quit and reopen Claude Desktop afterwards.
- **Cursor** (`~/.cursor/mcp.json`): an HTTP entry with the token.
- **VS Code**: an HTTP entry with the token in `~/.copilot/mcp-config.json` (Copilot Global, which VS Code's MCP
  documentation names for new configurations; or `$COPILOT_HOME` when set). An entry in the older user profile
  `mcp.json`, which VS Code deprecated, is moved there by Connect and taken out by Remove.

Connect keeps every other server and setting in the file, saves a backup next to it (`.mirror-howl-backup`) and
replaces it in one step; a file it cannot read (for example JSON with comments) is never written. An entry you made by
hand under another name is updated, not duplicated. **Test** does a real MCP handshake with what the tool saved,
**Remove** takes the entry out again, and **New Token** updates every connected tool. For any other MCP client, Set up
by hand has the command or JSON to copy, for example:

```sh
claude mcp add --transport http --scope user mirror-howl http://127.0.0.1:48300/mcp --header "Authorization: Bearer <token>"
```

For MCP clients that only speak stdio, use the zero-dependency proxy (Node 18 or later):

```sh
claude mcp add mirror-howl -e MIRROR_HOWL_TOKEN=<token> -- node /path/to/mirror-howl/mcp/mirror-howl-mcp.mjs
```

Agents can also record: `start_recording` (optional `mode`: `clean` or `demo`, and `sound`) and `stop_recording`, which
returns the file path and duration. Every tool is in [docs/mcp-tools.md](docs/mcp-tools.md).

## Camera

Open Camera Settings from the "…" menu, the gear on the camera picture, or Device, Camera Settings. Click the picture
to focus and expose there (with Cinematic on, it chooses who stays sharp). Pro controls (ISO, shutter, lens position,
white balance, color) appear only when the camera supports them. Apple Log appears only on cameras that offer it.
Portrait, Studio Light, Reactions and Background can't be turned on by apps; **Video Effects…** opens the panel on
the device. Presets save the current settings by name, per device.

### Background camera on iPhone (optional)

iOS pauses the camera when an app goes to the background. iPad keeps it running (multitasking camera access). On
iPhone, keep Mirror Howl open while it streams the camera; the Mac says so when it pauses. The screen broadcast
keeps running in the background on both.

Apple offers a managed entitlement, `com.apple.developer.avfoundation.multitasking-camera-access`, that lets an iPhone
app keep the camera in the background. It needs Apple's approval for your team (see Apple's documentation for
[`AVCaptureSession.isMultitaskingCameraAccessEnabled`](https://developer.apple.com/documentation/avfoundation/avcapturesession/ismultitaskingcameraaccessenabled)).
If you have it, add `ENABLE_MULTITASKING_CAMERA = YES` to your `Config/Signing.local.xcconfig`; the build then uses
`Apps/MirrorHowl/MirrorHowl+MultitaskingCamera.entitlements`. iPad does not need it.

## Files and screenshots

- **Mac to device:** drop files on a device's window. They go to the Files app: On My iPhone or On My iPad, Mirror
  Howl, Received. In the app, Files lists them: tap one to open it (share it or save it to Photos from there), drag it
  out on iPad, or Show in Files. Photos and videos can also be saved to Photos by themselves (a switch in the app).
- **Device to Mac:** in the device app, Files, Send to Mac: Files or Photos; drop items on the app (iPad); or Share,
  Mirror Howl in any app. They go to `~/Downloads/Mirror Howl`, and a message on the device's window has Show in
  Finder. Received Files (the strip's "…" menu or the Device menu) lists what that device sent, newest first, with
  files still coming in and their progress: click one to show it in Finder, double-click to open it. The device list shows the latest
  ones from every device with who sent them (Show All for the rest), and Settings, Files lists them all. The three
  lists stay in step: right-click a file, link or text for Remove from List or Move to Trash, press Delete to take the
  selected rows off the list, or click **Clear** ("Remove 3 files from the list? The files stay in Finder.", with Move
  to Trash as the other choice).
- **Screenshots:** ⌃⌘S, the strip button or the menu saves a PNG of the current picture into your Mac's screenshot
  folder (the one ⌘⇧3 uses, else the Desktop), named like macOS does. Each one Mirror Howl saves is also listed with the
  received files (the device list, Received Files under Screenshots, Settings, Files); only those, never your other
  screenshots. Click one to show it in Finder where it is. Remove from List, Delete and Clear only take it off the
  list; Move to Trash (confirmed) trashes the file. Option-drag the picture out of the window to drop a PNG anywhere
  (that copy is not listed).
- **Device to device:** Send to lists the other devices; see [File sharing](#file-sharing) and
  [docs/file-sharing.md](docs/file-sharing.md).
- The device app must be open to receive. Files up to 2 GB.

## Recording

Click **Record** in a device window's toolbar (next to Screenshot), choose Device, Start Recording, or press ⇧⌘R. A
red timer runs while it records; click it again to stop. Right-click Record (or Device, Record) to pick a mode for
this recording; Settings, Recording sets the default mode and sound.

- **Clean** saves the screen exactly as the device sends it: its own H.264 or HEVC, written into a `.mov` without
  re-encoding, so the Mac uses almost no CPU. The size is what the device streams (iOS picks the broadcast size;
  Android sends up to 1920 on the long edge). A movie track has one size and one rotation, so when the device turns
  or changes resolution the recording continues in a new file, `... part 2.mov`.
- **Demo** draws the screen inside the device frame (the same corners, Dynamic Island, notch or camera as the
  window), shows a soft circle where you click and where an agent taps or swipes, and can add your voice from the
  Mac's microphone (off by default; it uses the Mac's current input and changes no settings). It is encoded on the
  Mac's hardware video encoder (HEVC, else H.264) into an `.mp4`.
- **Device sound** (optional, off by default). iPhone and iPad: the apps' sound from the broadcast (not the
  microphone). Android 10 and later: only apps that allow audio capture are heard (calls and some apps never are), and
  Android asks for the microphone permission once (Screen, Allow Sound in the app). Devices need this version of the
  app; older ones record without sound. The recording uses the same sound stream the Mac plays live (see
  [Sound](#sound)), and still gets it while the window's sound is muted.
- Files are named `<device> <date> at <time>.mov` (or `.mp4`) and listed under Recordings in the device's files panel
  and in the device list; click one to show it in Finder, double-click to play it. Right-click for Remove from List
  or Move to Trash, press Delete to take it off the list, or use Clear.
- A short reconnect does not stop the recording: the last picture holds until the stream is back. Removing the
  device, sharing gone for a minute or quitting the app stops it and finishes the file.
- Agents use `start_recording` and `stop_recording` (see [docs/mcp-tools.md](docs/mcp-tools.md)).

## Sound

While a device shares its screen, the Mac plays the device's sound live on its current output (speakers, headphones,
AirPods: whatever macOS uses now; switching outputs while it plays is followed), and an iPhone or iPad stays silent,
just like iPhone Mirroring: its sound comes out of the Mac only, and when mirroring ends it sounds as before. Both are
on by default, with no setup.

- **Speaker button** in the window's toolbar (move the pointer to the top): click to mute or unmute this device;
  right-click, Volume… for a slider. The volume is this device's level on the Mac only: Mirror Howl never changes your
  Mac's audio devices or system volume. Both are remembered per device. The Device menu has Play Sound on Mac / Mute
  Sound on Mac and Sound Volume on Mac, and the "…" menu has them when the button does not fit.
- **Settings, Devices, Play device sound on Mac** turns it on or off for every device (each window's button then
  overrides it for that device).
- **Mute stops the sound at the source**: the Mac asks the device to stop capturing and sending it, which saves the
  device's battery and Wi-Fi. A recording with sound still gets it.
- **iPhone and iPad can stay silent while the Mac plays them (off by default).** Mirror Howl never changes the
  device's volume on its own. Turn it on in the speaker button's menu (Keep iPad Silent While the Mac Plays) for one
  device, or in Settings, Devices, Keep iPhone and iPad silent while the Mac plays, for all. Then, when the Mac
  starts playing a device's sound, it notes the device's volume and turns it to 0 with fast touch volume presses (the volume indicator shows on the device for a
  moment). The Mac still hears everything: ReplayKit's app audio does not follow the device's volume (measured on an
  iPad Pro, iPadOS 27.2, with a 440 Hz tone in YouTube: the same level, peak 0.22, at device volume 15/16, about
  11/16, 3/16 and 0). The level comes back when sharing stops (from the Mac, the device, a menu or an agent; after
  2 s, so a short reconnect does not make the device loud for a moment), when the Mac's sound is turned off for the
  device, when it disconnects, or when Mirror Howl quits. The level is stored until it is back, so after a crash or
  a lost connection it is put back as soon as fast touch reaches the device again.
  - If you turn the device up yourself while it is silent, Mirror Howl leaves your level as it is, also afterwards.
  - Volume buttons move in steps of 1/16: a level set with the slider between two steps comes back to the nearest
    step.
  - It needs fast touch (to press the buttons) and this version of the device app (which tells the Mac its volume).
    Without them the device keeps playing its own sound; turn it down by hand.
- **Android keeps playing its own sound too**: Mirror Howl does not change the phone's volume. Turn it down to
  avoid an echo.
- **iPhone and iPad** send the apps' sound from the screen broadcast (ReplayKit app audio, never the microphone).
  Sound from Safari web pages may be silent on some devices: on an iPad Pro with iPadOS 27.2 it arrived silent (an
  HTML audio element and Web Audio) while the YouTube app's sound came through, but on an iPhone 16 with iOS 27.2.1 a
  tone played in Safari came through. Protected content may be silent too.
- **Android 10 and later** capture the sound of apps that allow it (media, games). Apps that forbid capture, and
  calls, stay silent: this is Android's rule, not a setting. Android needs the microphone permission for any sound
  capture: until you allow it, the window says "Allow sound in Mirror Howl on the phone". Open Mirror Howl on the
  phone, tap Allow Sound under Screen, and the sound starts by itself (the Mac asks again every few seconds). Nothing
  is recorded from the microphone.
- **Latency.** A small buffer that follows the network's jitter keeps sound close to the picture; when sound piles
  up (after a stall, a burst, or clock drift) the oldest part is dropped rather than letting it drift behind: the Mac
  never adds more than its target plus 120 ms to the delay the device and the network already have. Measured from the
  device's capture time to the Mac's speaker: about 75 to 105 ms on the iPad over the direct link (ReplayKit hands the
  sound over in runs of 23 ms, up to about 45 ms apart), about 110 to 130 ms on Android over the router (109 to 131 ms
  measured on a realme narzo N53); the picture is about 15 ms. Sound is therefore about a tenth of a second behind the
  picture, a little more on Android. After a reconnect or a sample rate change it starts again by itself.
- **Bluetooth headphones and speakers add their own delay**, which the Mac's figure includes: measured 345 ms for a
  Bluetooth headset (output latency read from Core Audio), so the sound reached the ear about 0.43 s after the iPad
  played it. Wired or built-in outputs add a few milliseconds.
- **iPadOS can add its own delay** that the Mac cannot remove: after another app takes the audio (measured: opening
  Panda Stream, which uses the microphone, and coming back), ReplayKit hands the broadcast its sound about 0.2 to
  0.4 s late and keeps it that late; several such changes add up (seconds over a long session). The window then says
  how far behind the sound is; stop and start sharing to catch up, which starts a fresh broadcast at about 0.1 s.
- Agents: `get_device_info` reports `sound` (`on`, `live`, `volume`, `state`, `latencyMs`, and `deviceSilent` on
  iPhone and iPad), and `set_device_sound`
  turns it on or off and sets the volume (see [docs/mcp-tools.md](docs/mcp-tools.md)).

## Privacy

Everything stays on your local network. There is no cloud service, no account and no analytics.

- The screen and camera go straight from the device to your Mac over a direct peer-to-peer Wi-Fi link, not through
  your router (unless you pick Router in Settings, or the direct link is not available).
- Only paired devices are accepted. Pairing uses a one-time 6-digit code and gives the device a long random token.
- Optional app lock: with Settings, Devices, Require Touch ID to open turned on, the mirror window locks at launch and
  after idle time (15 minutes by default) until Touch ID or the Mac login. It is off by default, and there is no idle
  lock while it is off.
- The MCP server only listens on `127.0.0.1`, and agents need the token.
- Agents see what is on the device screen. They are told to use the camera only when you ask for it. The camera stays
  off until you, an agent you asked, or an app using Mirror Howl Camera turns it on.

## Limitations

- Control uses private, undocumented developer services of iOS 27; Apple can change them. Without them (iOS 26,
  Developer Mode off, or the device not paired with this Mac) the Mac mirrors the screen but cannot control it.
- Agents read the screen with text recognition: icons and pictures without text are not listed, so agents tap those by
  position from a screenshot.
- Typing sends hardware key presses with the US layout: other characters (accents, emoji) go through the clipboard.
- iOS shows its "Live Broadcast ... has stopped" alert when sharing ends because of a problem (the Mac refused it or
  was away for more than 30 seconds). Stopping it yourself, on the Mac or in the device app, ends it without the alert.
- The video is not encrypted. UDP video is signed so nobody else can inject frames, but anyone nearby who captures
  the peer-to-peer or Wi-Fi traffic could see it. Use it where you trust the people around you.
- iOS decides the broadcast's frame size (on the test iPad, 1918 x 1322 instead of the panel's 2420 x 1668) and sends
  frames only when the screen changes.
- Sharing stops when the device locks. On iPhone the camera pauses when the app is in the background.
- Protected content (some video apps) shows as black.
- Device sound is about 0.1 s behind the picture, more with Bluetooth output or after iPadOS adds its own delay (see
  [Sound](#sound)). An Android phone keeps playing its own sound, and Android apps that forbid capture are silent on
  the Mac.
- Rotate from the Mac does not turn every iPhone: an iPhone 16 on iOS 27.2.1 ignores the turn (Apple's own
  `devicectl` too). The Mac then says so; turn the iPhone by hand.
- Scroll wheel and trackpad gestures in the mirror window are not mapped yet. Use drag to scroll.

## Debugging

Debug builds have an overlay (⌥⌘D) with codec, size, frame rate, bit rate, decode time, glass-to-glass latency (p50
and p95), the network path (peer-to-peer or router) and the transport (UDP or TCP), the input queue and the last input time, and
a sound line (state, latency next to the video's, buffer and target, underruns, dropped sound, arrival gaps, level in
and out). Logs are in Console under the subsystem `MirrorHowl` (categories input, network, encoder, camera, sound,
errors); the sound line is also logged every 5 s while sound plays, and the broadcast's memory line every minute
counts the sound runs ReplayKit handed over and sent. Debug builds also log a flash test: a white flash in the middle
of the picture and a click after quiet each log their Mac time, to compare sound with picture.

## Build and test from the command line

```sh
xcodegen generate
xcodebuild -project MirrorHowl.xcodeproj -scheme MirrorHowl -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project MirrorHowl.xcodeproj -scheme MirrorHowlMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
(cd MirrorHowlKit && swift test)
node mcp/test/proxy.test.mjs
```

Release files (the DMG, the sideload IPA, the APK and their checksums) are built and uploaded to the GitHub release
with `scripts/release-assets.sh`. It needs the maintainer's signing identities and keys; see the comment at its top. With `--testflight` it also uploads the
iPhone and iPad app to App Store Connect. Build numbers are simple counters in `project.yml`: `IOS_BUILD_NUMBER` (the
last App Store Connect upload; the script raises it by one for each upload and commits it, so builds read 0.5.0 (2),
0.5.0 (3) and so on) and `MAC_BUILD_NUMBER` (raise it by hand when the Mac app changes). Android keeps `versionCode`
in `Android/app/build.gradle.kts`, raised by one for each release.

## Related project

**[Panda Stream](https://github.com/proSamik/panda-stream)** turns an iPad Pro into a live-streaming studio: your Mac
sends its screen to the iPad, which mixes the scenes and streams to Twitch, YouTube or any RTMPS server. Same author,
same open-source license.

## Sponsor

Mirror Howl is free and open source. If it saves you time, please consider
[sponsoring me on GitHub](https://github.com/sponsors/prosamik). It keeps the project going.

## License

GNU AGPL-3.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). The CoreDevice protocol code follows pymobiledevice3
(GPL-3.0); see NOTICE.

Contributions are welcome, see [CONTRIBUTING.md](CONTRIBUTING.md).
