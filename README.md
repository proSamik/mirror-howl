<p align="center"><img src="docs/images/icon.png" width="128" height="128" alt="Mirror Howl app icon: a howling wolf"></p>

<p align="center">
  <a href="https://github.com/proSamik/mirror-howl/stargazers"><img src="https://img.shields.io/github/stars/proSamik/mirror-howl?style=social&label=Star%20this%20repo" alt="Star this repo on GitHub"></a>
  &nbsp;
  <img src="https://visitor-badge.laobi.icu/badge?page_id=proSamik.device-mirroring&left_text=Page%20views" alt="Page views">
  &nbsp;
  <a href="https://github.com/sponsors/prosamik"><img src="https://img.shields.io/badge/Sponsor-%E2%9D%A4-db61a2?logo=githubsponsors&logoColor=white" alt="Sponsor on GitHub"></a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-iOS%20%7C%20iPadOS%20%7C%20macOS-000000?logo=apple&logoColor=white" alt="Platforms: iOS, iPadOS, macOS">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/MCP-server-6741d9" alt="Built-in MCP server">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-blue" alt="License: AGPL-3.0"></a>
</p>

# Mirror Howl

Mirror your iPhone or iPad screen to your Mac over a direct peer-to-peer Wi-Fi link (like AirDrop), control it with the
mouse and keyboard, use its camera with full control (and as a Mac webcam), and let AI agents see and control it
through an MCP server built into the Mac app.

> Want to live-stream from an iPad Pro with your Mac screen? See [Panda Stream](https://github.com/proSamik/panda-stream).

**Supported:** iPhone (iOS 26 or later) and iPad (iPadOS 26 or later) with a Mac (macOS 26 or later). Fast touch,
typing and the agent tools need iOS/iPadOS 27 with Developer Mode. Android phones and tablets are in progress.

This is an open-source, self-install project. It is not on the App Store: you build the apps with Xcode and install
them yourself. Every iOS build must be signed with your own team. A free Personal Team works, but apps it signs stop
working after 7 days; rebuild to renew them. A separate App Store version without agent control may come later.

## Screenshots

<table>
  <tr>
    <td align="center" valign="top"><img src="docs/images/mac-pair.png" height="360" alt="Pair New Device on the Mac"><br><sub>Mac: pairing</sub></td>
    <td align="center" valign="top"><img src="docs/images/iphone-app.png" height="360" alt="The Mirror Howl app on iPhone"><br><sub>iPhone app</sub></td>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/images/ipad-app.png" height="360" alt="The Mirror Howl app on iPad"><br><sub>iPad app</sub></td>
    <td align="center" valign="top"><img src="docs/images/mac-iphone-window.png" height="360" alt="The iPhone mirrored on the Mac, shaped like the iPhone"><br><sub>iPhone mirrored</sub></td>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/images/mac-ipad-window.png" height="360" alt="The iPad mirrored on the Mac with the toolbar"><br><sub>iPad mirrored with the toolbar</sub></td>
    <td align="center" valign="top"><img src="docs/images/mac-ipad-portrait.png" height="360" alt="The iPad in portrait on the Mac"><br><sub>iPad in portrait</sub></td>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/images/mac-settings-devices.png" height="360" alt="Mac Settings, Devices"><br><sub>Settings: Devices</sub></td>
    <td align="center" valign="top"><img src="docs/images/mac-settings-control.png" height="360" alt="Mac Settings, Control: fast touch ready"><br><sub>Settings: Control</sub></td>
  </tr>
</table>

<p align="center"><sub>Move the pointer to the top of a device window for the toolbar. Real screenshots from an iPad Pro 11-inch (M4),
an iPhone 16 and a MacBook Air. Personal names are blurred.</sub></p>

## What it does

- **Live mirror.** Each device gets its own window, shaped like the device: its real screen corners, a rim (a slim
  black bezel on iPad), the camera dot or Dynamic Island, at real size (1 Mac point per device point, or the largest
  that fits). Several devices can be connected at once. Move the pointer to the top of a window for Home Screen
  (⌘1), App Switcher (⌘2), Spotlight (⌘3), Rotate (⌘R), Screenshot (⌘S), the Screen/Camera switch and a "…" menu.
- **Control from the Mac.** Click to tap, drag to swipe, hold to long press, type on the Mac keyboard. With fast touch
  a tap reaches the device in about 30 ms.
- **Start sharing from the Mac.** The Mac starts the screen broadcast by itself (Settings: Start sharing
  automatically): it opens the sharing sheet on the device and taps Start Sharing with fast touch.
- **Camera.** Front, back wide, ultra wide and telephoto; zoom; Cinematic (background blur) with a blur slider; Center
  Stage; focus and exposure by clicking the picture; manual ISO, shutter, focus and white balance; HDR, resolution,
  frame rate, stabilization; Video Effects; presets; Mac preview tools (grid, histogram, zebra, focus peaking).
  Only what the active camera supports is shown.
- **Mac webcam.** "Mirror Howl Camera" in FaceTime, Zoom, OBS, browsers and other apps (720p or 1080p).
- **Files, screenshots and clipboard.** Drop files on a device window to send them. Send files and photos from the
  device. Screenshots go to your Mac's screenshot folder. Send the Mac clipboard to the device and back.
- **AI agents.** A built-in MCP server lets agents take screenshots, read the text on the screen, tap (by position
  or text), swipe, type, open apps, use the clipboard and system navigation, rotate, control the camera when asked,
  and send files.

## How it works

![Architecture: the iPhone or iPad, the Mac app and the other apps on the Mac](docs/images/architecture.png)

<sub>Source: [docs/images/architecture.excalidraw](docs/images/architecture.excalidraw) (open it in
[Excalidraw](https://excalidraw.com) to edit).</sub>

1. **The device app (MirrorPad, shown as Mirror Howl)** finds the Mac with Bonjour, pairs with a 6-digit code, has
   the Start Sharing and Stop Sharing button, streams the camera on request, and sends and receives files.
2. **The broadcast extension (MirrorPadBroadcast)** encodes every screen frame at the size iOS gives it (HEVC, or
   H.264 when HEVC can't start; low-latency, adaptive bit rate) and sends it straight to the Mac.
3. **The direct link.** The device connects to the Mac over peer-to-peer Wi-Fi (AWDL, the link AirDrop and Continuity
   use), not through your Wi-Fi router. Video goes over UDP on that link (signed datagrams, a fresh keyframe when one
   is lost), with TCP for control and as the fallback. Measured glass-to-glass latency: about 16-19 ms median (21 ms
   p95) on iPad and about 20-26 ms median (29-38 ms p95, while swiping non-stop) on iPhone. If the direct link is not
   ready in 3 seconds, the device connects through the router and tries the direct link again every minute.
   Settings, Connection: **Direct** (default) or **Router**.
4. **The Mac app (Mirror Howl)** decodes the video in hardware and shows the newest frame at once, one window per
   device, and runs the MCP server on `127.0.0.1:48300`.
5. **Fast touch (built in)**: the Mac app sends touches, buttons and keys through iOS 27's CoreDevice HID service, over
   the tunnel macOS already keeps to paired devices. Over the same tunnel it uses CoreDevice's other developer
   services to open and list apps, take screenshots, read and set the clipboard, read the lock state and the
   orientation, and rotate. See [docs/coredevice-hid.md](docs/coredevice-hid.md).
6. **The Mac camera extension (MirrorCamera)**: a Core Media IO camera extension inside the Mac app.

### Direct link vs router

Mirror Howl sends the screen over a direct peer-to-peer Wi-Fi link (AWDL, the link AirDrop uses). Most screen
sharing tools go through your Wi-Fi router instead, so every frame crosses the air twice and waits in the router's queue
behind other traffic. Measured on the same devices and network, 40 seconds of non-stop swiping, glass-to-glass:

| Device | Direct, typical (p50) | Direct, worst 5% (p95) | Router, typical (p50) | Router, worst 5% (p95) |
|---|---|---|---|---|
| iPad Pro 11-inch (M4) | 17 ms | 26 ms | 24 ms | 98 ms |
| iPhone 16 | 21 ms | 34 ms | 34 ms | 110 ms |

Through the router the typical delay is about 1.5 times higher and the worst frames are about 4 times later, which
shows as stutter while scrolling. The router is still the fallback when the direct link is not ready.

![Direct link vs router: one hop over peer-to-peer Wi-Fi, or two hops through the router with its queue](docs/images/network-paths.png)

<sub>Source: [docs/images/network-paths.excalidraw](docs/images/network-paths.excalidraw).</sub>

### The video path

Every screen frame goes from ReplayKit to the hardware encoder, is split into signed datagrams and crosses the direct
peer-to-peer link. The Mac checks each signature, decodes in hardware and shows the newest frame at once. Lost data is
answered with a fresh keyframe, and the bit rate follows the loss the Mac reports every second.

![Video path: ReplayKit, encoder, signed UDP over AWDL, receiver, hardware decode, newest frame](docs/images/video-path.png)

<sub>Source: [docs/images/video-path.excalidraw](docs/images/video-path.excalidraw).</sub>

### The control path

Clicks and keys in a device window, and the tools an agent calls, go to one place per device. Touches, buttons and
typing go through fast touch; apps, screenshots, the clipboard, the lock state and rotation through the other CoreDevice
services on the same tunnel. Agents read the screen with text recognition (Vision) on the newest picture, and start
sharing by having the device app open its sharing sheet, then tapping Start Sharing.

![Control path: you and AI agents, the input router, fast touch and the Agent Bridge](docs/images/control-path.png)

<sub>Source: [docs/images/control-path.excalidraw](docs/images/control-path.excalidraw).</sub>

The shared code (wire protocol, pairing, files, coordinate mapping, gestures, camera control, the MCP JSON-RPC handling
the CoreDevice protocol and the text recognition for agents) lives in the `MirrorKit` Swift package and has unit tests.

See [docs/protocol.md](docs/protocol.md) for the wire protocol and [docs/mcp-tools.md](docs/mcp-tools.md) for the tools.

## Setup

You need a Mac with Xcode 26 or later, an iPhone or iPad with iOS or iPadOS 26 or later (27 for fast touch), Wi-Fi
turned on on both (the mirror uses a direct peer-to-peer link, like AirDrop), and an Apple ID signed in to Xcode. Keep
both on the same Wi-Fi network as well: pairing over the network and fast touch use it.

### 1. Get the code and generate the project

```sh
git clone <this repository> device-mirroring
cd device-mirroring
brew install xcodegen          # if you do not have it
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
```

Edit `Config/Signing.local.xcconfig`: set `DEVELOPMENT_TEAM` to your Team ID and `BUNDLE_ID_PREFIX` to your own
reverse-DNS prefix (for example `com.yourname`). This file is git-ignored. Then:

```sh
xcodegen generate
open DeviceMirroring.xcodeproj
```

### 2. Build the Mac app

Pick the **MirrorMac** scheme and **My Mac**, then Run. Allow Local Network access when macOS asks. A Release build opens
locked: unlock it with Touch ID or your Mac login (Settings, ⌘,, can turn this off). A Debug build, the default when you
Run from Xcode, does not lock.

The Mac app is **not sandboxed**: it talks to the system's device pairing service, reads the socket table to find a
device's tunnel and writes to your screenshot folder, which the App Sandbox does not allow. It keeps the Hardened
Runtime.

### 3. Build the device app

On the iPhone or iPad, turn on Developer Mode (Settings, Privacy & Security, Developer Mode) and connect it to the Mac
by cable once. Pick the **MirrorPad** scheme and your device, then Run. With a free account, trust yourself on the
device: Settings, General, VPN & Device Management.

### 4. Pair

<p align="center"><img src="docs/images/mac-pair.png" width="460" alt="Pair New Device on the Mac: open Mirror Howl on the device, pick this Mac, enter the 6-digit code"></p>

1. The Mac window shows a 6-digit code (later: Device, Pair New Device, ⇧⌘P).
2. On the device, open Mirror Howl, allow Local Network access, pick your Mac and enter the code (or click Copy on
   the Mac and Paste on the device).

Pairing happens once per device. After that the device connects by itself when the app is open, and its window opens.

### 5. Fast touch

Nothing to install: the Mac app starts fast touch by itself for each device that connects. Each device needs
iOS/iPadOS 27, Developer Mode, and to be paired with this Mac (connecting it once by cable and trusting the Mac does
that). Settings, Control shows each device's state: "Fast touch (CoreDevice)" or "Not set up", and why.

### 6. Share the screen

The Mac starts sharing by itself when the device app connects (Settings, Devices, Start sharing automatically), or
click **Start Sharing** in the window. On the device, tap **Start Sharing** in Mirror Howl, then **Start Sharing**
in the sheet. Stop it from the Mac, with **Stop Sharing** in the device app, from Control Center, or from the status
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

Settings (⌘,), Agent, has a ready-to-paste command:

```sh
claude mcp add --transport http device-mirroring http://127.0.0.1:48300/mcp --header "Authorization: Bearer <token>"
```

For MCP clients that only speak stdio, use the zero-dependency proxy (Node 18 or later):

```sh
claude mcp add device-mirroring -e DEVICE_MIRRORING_TOKEN=<token> -- node /path/to/device-mirroring/mcp/device-mirroring-mcp.mjs
```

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
`Apps/MirrorPad/MirrorPad+MultitaskingCamera.entitlements`. iPad does not need it.

## Files and screenshots

- **Mac to device:** drop files on a device's window. They go to the Files app: On My iPhone or On My iPad, Device
  Mirroring, Received. Photos and videos can also be saved to Photos (a switch in the device app).
- **Device to Mac:** in the device app, Send Files to Mac or Send Photos to Mac. They go to `~/Downloads/Mirror Howl`.
- **Screenshots:** ⌘S, the strip button or the menu saves a PNG of the current picture into your Mac's screenshot
  folder (the one ⌘⇧3 uses, else the Desktop), named like macOS does. Option-drag the picture out of the window to drop
  a PNG anywhere.
- The device app must be open to send or receive. Files up to 2 GB.

## Privacy

Everything stays on your local network. There is no cloud service, no account and no analytics.

- The screen and camera go straight from the device to your Mac over a direct peer-to-peer Wi-Fi link, not through
  your router (unless you pick Router in Settings, or the direct link is not available).
- Only paired devices are accepted. Pairing uses a one-time 6-digit code and gives the device a long random token.
- The Mac window locks at launch and after 15 minutes idle (Touch ID or the Mac login). Debug builds run from Xcode
  do not lock unless you turn it on in Settings.
- The MCP server only listens on `127.0.0.1`, and agents need the token.
- Agents see what is on the device screen. They are told to use the camera only when you ask for it. The camera stays
  off until you, an agent you asked, or an app using Mirror Howl Camera turns it on.

## Limitations

- Control uses private, undocumented developer services of iOS 27; Apple can change them. Without them (iOS 26,
  Developer Mode off, or the device not paired with this Mac) the Mac mirrors the screen but cannot control it.
- Agents read the screen with text recognition: icons and pictures without text are not listed, so agents tap those by
  position from a screenshot.
- Typing sends hardware key presses with the US layout: other characters (accents, emoji) go through the clipboard.
- Stopping sharing in the device app makes iOS show its "Live Broadcast ... has stopped" alert.
- The video is not encrypted. UDP video is signed so nobody else can inject frames, but anyone nearby who captures
  the peer-to-peer or Wi-Fi traffic could see it. Use it where you trust the people around you.
- iOS decides the broadcast's frame size (on the test iPad, 1918 x 1322 instead of the panel's 2420 x 1668) and sends
  frames only when the screen changes.
- Sharing stops when the device locks. On iPhone the camera pauses when the app is in the background.
- Protected content (some video apps) shows as black.
- Scroll wheel and trackpad gestures in the mirror window are not mapped yet. Use drag to scroll.

## Debugging

Debug builds have an overlay (⌥⌘D) with codec, size, frame rate, bit rate, decode time, glass-to-glass latency (p50
and p95), the network path (peer-to-peer or router) and the transport (UDP or TCP), the input queue and the last input time. Logs are in Console
under the subsystem `DeviceMirroring` (categories input, network, encoder, camera, errors).

## Build and test from the command line

```sh
xcodegen generate
xcodebuild -project DeviceMirroring.xcodeproj -scheme MirrorPad -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project DeviceMirroring.xcodeproj -scheme MirrorMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
(cd MirrorKit && swift test)
node mcp/test/proxy.test.mjs
```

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
