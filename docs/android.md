# Android (protocol version 1 additions)

The Android app (`Android/`, application id `com.prosamik.mirrorhowl`) speaks the same wire protocol as the iPhone and
iPad app ([protocol.md](protocol.md)): the same Bonjour service, pairing, `hello`, frames, video, UDP, camera and files.
This page lists what is different on Android and the messages added for control. Nothing here changes an existing
layout; the new message types are `0x60` to `0x67`, which no other message uses.

Android has no CoreDevice, so the Mac cannot reach the phone through a developer tunnel. Control goes over the app's
own connection instead, carried out on the phone by an accessibility service the person turns on once. No developer
options, no USB debugging.

## Connections

The same two TCP connections as iOS, both opened by the app:

| Role        | Opened                         | Carries |
|-------------|--------------------------------|---------|
| `app`       | while paired (a foreground service keeps it in the background) | pairing, device info, app state, camera (channel 2), files (channel 3), control (`0x60` to `0x67`) |
| `broadcast` | while the screen is shared     | device info, screen (channel 1), `extensionStatus` |

The phone finds the Mac with NSD (`_devmirror._tcp`) and remembers the last address and port. The Mac's listener port
is not fixed, so typing an address in the app needs `address:port` (phase 2: show it in the Mac's pairing sheet, or use
a fixed port).

The Android control messages (`0x60` to `0x67`, below) go only to a Mac whose `authResult` lists `"androidControl"` in
`features` (`{"ok": true, "macName": "...", "features": ["androidControl"]}`). A Mac without `features` is older and
closes the connection on a type it does not know, so the phone leaves them out and everything else keeps working.

Android cannot use AWDL, so the connection always goes through the Wi-Fi network (the Mac's Connection setting has no
effect; `connectionMode` is ignored). UDP video works as documented: the phone derives the key, sends probes on
channel 0 every 200 ms, switches to UDP on `udpReady`, adapts to `videoFeedback` and falls back to TCP after two silent
feedbacks or 2.5 s without one.

## Pairing

The phone pairs the three ways the iPhone and iPad app does ([protocol.md](protocol.md), "Pairing", "Pairing link" and
"Pairing by approval"). The first screen offers them in this order:

1. **Scan QR Code.** The app registers `mirrorhowl://pair` (an intent filter with `BROWSABLE`), so the Camera app or
   Google Lens opens it; the app's own scanner uses CameraX and ML Kit's bundled barcode model (QR only, no Google Play
   services needed). After "Pair with (Mac)?" the app sends `pairRequest` with the link's `code`, trying `hosts` with
   `port` first, then the Mac NSD found with the link's `id` (TXT `id`), else its `name`.
2. **Macs nearby.** Tapping a Mac sends `pairApprovalRequest` (`deviceFamily` `android`, `model` from `Build.MODEL`, a
   16-byte nonce). On `pairChallenge` both show the 6-digit number; `pairResult` comes once the Mac's user allows it
   (the 8-second answer timeout is off while the Mac waits for its user; the app gives up after 70 seconds).
3. **Enter a Code**, the fallback: the typed-code `pairRequest`. With no Mac found, the app asks for `address:port`.

While the app is in front and not paired it advertises `_mirrorhowl-dev._tcp` (service name: the phone's name; TXT `id`,
`name`, `family` `android`, `model`, `pv` `1`) on a listener of its own. A Mac's `pairInvite` gets the phone's
`pairChallenge` and the prompt "Pair with (Mac)? Make sure both show 482 913." with Allow and Don't Allow; Allow sends
`pairDecision` with the phone's id, name, family and model, and the token from `pairResult` is stored with the invite's
`serviceName`, then the phone connects with `hello` as usual. A phone that is paired, pairing or already showing a prompt
answers `pairDecision` `{"allow": false}` at once. Pings on these connections are answered.

This follows the Mac's current implementation (MirrorHowlKit `ApprovalPairing.swift` and `PairLink.swift`, still being
finished at the time of writing); check it again once that work is pushed. The JVM tests pin the number to the vector in
protocol.md (`040554`) and two more made with Python's hashlib.

## Device info

```json
{
  "appBundleId": "com.prosamik.mirrorhowl", "deviceFamily": "android", "deviceId": "6F1C...",
  "displayCornerRadius": 28.5, "model": "RMX3761", "name": "realme RMX3761", "orientation": 1, "scale": 2.0,
  "screenHeightPixels": 1600, "screenHeightPoints": 800.0, "screenWidthPixels": 720, "screenWidthPoints": 360.0,
  "systemName": "Android", "systemVersion": "15"
}
```

- `deviceFamily` is `android` (new value; phase 2 adds it to `DeviceFamily`).
- Points are Android dp; `scale` is the density (often not a whole number, e.g. 2.625).
- Sizes are for the screen held upright (portrait), the short side as width, also on tablets whose natural orientation
  is landscape.
- `orientation`: `1` portrait, `3` upside down, `8` turned counter-clockwise (`Surface.ROTATION_90`, top on the left),
  `6` turned clockwise (`ROTATION_270`).
- `displayCornerRadius` is the top-left rounded corner from `Display.getRoundedCorner` (Android 12+), in dp; left out
  when unknown.
- Numbers are written as JSON numbers that may have a fraction (`2.0`); integer fields are always whole.

### Display shape

So the Mac can draw the phone's real outline, `deviceInfo` also carries the screen's shape, always for the screen held
upright (portrait), whatever the rotation:

```json
"cornerRadii": [24.0, 24.0, 24.0, 24.0],
"cutout": {"path": "M 0.4472 0.0 L 0.4472 0.04 L 0.5528 0.04 L 0.5528 0.0 L 0.4472 0.0 Z", "rects": [[0.4472, 0.0, 0.1056, 0.04]]}
```

- `cornerRadii`: `[topLeft, topRight, bottomRight, bottomLeft]` in dp, from `Display.getRoundedCorner` (Android 12+).
  Older Android, and phones that report 0 for every corner, send 24 dp for each.
- `cutout`: the notch or punch hole, in fractions 0 to 1 of the upright screen's width and height. `rects` are
  `[x, y, w, h]` from `DisplayCutout.boundingRects`; `path` is the outline as an SVG path (`M`, `L`, `Z`, points
  0.5 px apart from `Path.approximate` of `DisplayCutout.cutoutPath`), Android 12+ only. No cutout: the key is left out.
- `displayCornerRadius` stays for older Macs.

The values above are the realme narzo N53's (its vendor describes the teardrop as a 76 x 64 px box and reports square
corners). The broadcast connection sends `deviceInfo` again when the screen rotates; the shape does not change with it.

## Screen video

- MediaProjection mirrors the whole display (Android 14+ is asked for the entire screen, never a single app) into a
  hardware encoder: HEVC when the phone has a hardware HEVC encoder, else H.264 (High profile when offered). Long edge
  at most 1920, up to 60 fps, 8 Mbps adapting between 2 and 16 (minus 20% after a drop or loss above 2%, plus 10% after
  5 s without one), keyframe at least every 2 s, no B-frames, low-latency mode when the codec has it.
- **Frames are always upright.** The orientation byte in `videoFrame` is always `1`. When the phone turns, the encoder
  restarts at the turned size: a new `videoConfig` with the new `width` and `height` (landscape: wider than tall),
  then a keyframe, and a new `deviceInfo` says how the phone is held.
- The display draws into a GL pass-through that feeds the encoder, so a still screen still sends at least 4 frames a
  second (the last picture drawn again): some encoders, such as the realme narzo N53's Unisoc one, ignore
  `KEY_REPEAT_PREVIOUS_FRAME_AFTER` and otherwise drop to well under one frame a second. `requestKeyframe` is answered
  at once with a config and a keyframe of the last picture, without waiting for the screen to change.
- `pts` is the capture time on the phone's monotonic clock (`System.nanoTime`) in µs, the same clock as `pong`.
- When the screen turns off the broadcast connection sends `extensionStatus` `{"paused": true}`, and `{"paused": false}`
  plus a config and keyframe when it turns on. Memory fields are not sent.

### Starting and stopping

- `openBroadcastPicker` (`0x4C`) on the app connection means "start sharing" on Android. The app opens Android's
  consent dialog (Android asks every session; that cannot be skipped), and if control is on, its accessibility service
  taps **Start** within 10 seconds, but only in a system window that names Mirror Howl. The Mac does not need to bring
  the app to the front first; the app may open the dialog from the background because its accessibility service is on.
  Without control the person taps Start.
- Sharing has started when the `broadcast` connection says `hello`. `controlState` also reports it.
- `stopBroadcast` (`0x41`) on the broadcast connection stops sharing, as on iOS. Stopping on the phone sends `goodbye`.
- When the broadcast connection drops without either (the Mac app quits or restarts, Wi-Fi blips), sharing keeps the
  MediaProjection and connects again with a new `hello` every 2 seconds, for 30 seconds (15 before it first reached the
  Mac), as the iOS broadcast extension does; then it ends. On a new connection the phone sends `deviceInfo`, a config
  and a keyframe. The Mac counts the broadcast that comes back as sharing that kept running, not a new start.

### Sound on the Mac and in recordings

The broadcast `hello` lists `"deviceAudio"` in `features`. While the screen is shared and sound is on for the phone
(it is by default), or while the Mac records with sound, the Mac sends `audioCommand` `{"on": true}` (0x13), and
`{"on": false}` when the window's sound is muted and nothing records. On `on` the phone starts
`AudioPlaybackCaptureConfiguration` on the sharing MediaProjection (usages media, game and unknown; 48 kHz stereo
16-bit) and sends `audioFrame` (0x12) every 20 ms on the screen channel, and `audioStatus` (0x14) with the result. Only apps that allow capture are heard; calls and apps that opt out are not.
Android requires the microphone permission (`RECORD_AUDIO`) for any audio capture: the app asks only when the person
taps Allow Sound under Screen; without it, `audioStatus` says so with `"reason": "permission"`, the Mac window shows
"Allow sound in Mirror Howl on the phone" and the Mac asks again every 3 s, so sound starts once it is allowed. The
microphone itself is never recorded. Layouts are in docs/protocol.md, Device sound.

## Camera

Same messages as iOS (`cameraCommand`, `cameraStatus`, `cameraSettings`, `cameraCapabilities`, `requestKeyframe` and
`videoFeedback` on channel 2). 720p H.264 at 30 fps, 4 Mbps (2 to 6), upright (rotated on the GPU), never mirrored.
`cameraCapabilities` has every field the Mac decodes; Android fills `lenses` (`front`, `backWide`), zoom range, torch,
focus and exposure point, exposure bias; the iOS-only features are `false`. `cameraSettings` applies `lens`, `zoom`,
`torchLevel`, `focusPoint`, `exposurePoint` and `exposureBias`; other fields are ignored.

The picture follows how the phone is held, from the accelerometer (OrientationEventListener), so it works with
auto-rotate off and with the app in the background: portrait when the phone is upright (720 x 960 on the realme narzo
N53, a 4:3 sensor), landscape when it is turned. A turn that changes the size starts a new encoder, which sends a new
`videoConfig` and a keyframe. The front camera is not mirrored, as on iOS.

If the Mac turns the camera on while the app is in the background, Android only allows it from a visible screen: the
app opens an invisible screen for a moment (allowed with control on), or answers `cameraStatus` with an `error`.

## Files

The same messages. Files from the Mac go to `Download/Mirror Howl` (MediaStore, hidden until complete), names cleaned
like on the Mac and never overwritten ("photo 2.png"). `fileAck.savedName` is the saved name. Files sent from the phone
carry `contentType` as a uniform type identifier for common types (`public.jpeg`, `public.png`, `public.mpeg-4` and so
on) and leave it out otherwise.

Links and text (`shareItem`, docs/file-sharing.md): the app lists `"items"` in its `hello` features. Chrome's Share
and other apps' text shares (`ACTION_SEND` with `EXTRA_TEXT`) go through the same Send to list as files. Received
ones are kept in the app's Received list (newest 100) with Open (only http and https, in the browser) or Copy, and
post a notification while the app is in the background. Photos and files picked in the app keep their own name
(`OpenableColumns.DISPLAY_NAME`), or a dated one when that is only a number ("Photo 2026-12-12 10.25.33.jpg").

## Control messages

All on channel 0 (control) of the **app** connection. Coordinates are **dp** (the `points` of device info) with the
origin at the top left of the screen as it is held now, like iPhone and iPad tools. Every request with an `id` is
answered with `controlResult` (or `uiTree`) carrying the same `id`. If control is off, the answer is
`{"ok": false, "error": "Control is off on the phone. ..."}`.

| Type   | Name           | Direction     | Payload |
|--------|----------------|---------------|---------|
| `0x60` | touch          | Mac to device | binary, 10 bytes, see below (no answer) |
| `0x61` | gesture        | Mac to device | JSON `Gesture` |
| `0x62` | globalAction   | Mac to device | JSON `{"action": "home", "id": 4}` |
| `0x63` | inputText      | Mac to device | JSON `{"id": 5, "text": "hello", "replace": false, "submit": true}` |
| `0x64` | getUITree      | Mac to device | JSON `{"id": 6, "maxNodes": 1500}` |
| `0x65` | controlResult  | device to Mac | JSON `{"id": 5, "ok": true}` or `{"error": "...", "id": 5, "ok": false}` |
| `0x66` | uiTree         | device to Mac | JSON `UiTree` |
| `0x67` | controlState   | device to Mac | JSON `{"accessibility": true, "screenSharing": false}` |

### touch (0x60)

Live input from the Mac window (mouse down, drag, up), one finger:

```
u8 phase | u8 pointer | f32 x | f32 y        (10 bytes, big-endian IEEE 754 floats, dp)
```

- `phase`: `0` down, `1` move, `2` up, `3` cancel. `pointer` is `0` (other pointers are ignored for now).
- The phone continues one stroke without lifting (Android's continued gesture strokes), so a drag scrolls, a hold long
  presses and a quick down and up taps. Moves that arrive while a piece is still running are merged into the newest one.
  Example: down at (120.5, 300): `00 00 42f10000 43960000`; the frame is `0000000c 60 00` plus those 10 bytes.
- Send moves at most every 16 ms.

### gesture (0x61)

A whole gesture at once, for agents and toolbar buttons:

```json
{"id": 7, "strokes": [{"points": [{"t": 0, "x": 100, "y": 200}, {"t": 600, "x": 100, "y": 200}, {"t": 1000, "x": 300, "y": 200}]}]}
```

- Each stroke is a finger. Between points it moves in a straight line; the same place at two times holds it there.
  `t` is milliseconds from the start of the gesture.
- Tap: one stroke `[{t:0,x,y},{t:50,x,y}]` (a single point is also a 50 ms tap). Long press: `[{t:0},{t:1000}]` at one
  place. Swipe: `[{t:0, from},{t:300, to}]`. Drag (long press then move): the example above. Pinch: two strokes.
- At most 10 strokes and 60 seconds; times must not go back. Points are clamped into the screen.
- Answered with `controlResult` when the gesture finished (or `ok: false` when it was interrupted, for example by a
  touch on the phone).

### globalAction (0x62)

`action` is one of `home`, `back`, `recents`, `notifications`, `quickSettings`, `lockScreen`, `screenshot`,
`powerDialog`. Answered with `controlResult`. `screenshot` saves Android's own screenshot on the phone.

`openApp:<package>` (for example `openApp:com.android.settings`) opens that app or brings it to the front; the MCP tool
`launch_app` sends it with the package name as `bundle_id`. The accessibility service starts the app's launcher
activity, so it works exactly when taps do. Errors: not a package name, no such app (or it has no launcher entry).
An older app answers `Unknown action`.

`rotate` turns the screen between portrait and landscape; `rotate:<side>` turns it to one side, with the Mac's
(UIKit's) interface names: `rotate:portrait`, `rotate:landscapeRight` (the phone turned counter-clockwise, top on the
left, `Surface.ROTATION_90`), `rotate:portraitUpsideDown` (`ROTATION_180`), `rotate:landscapeLeft` (`ROTATION_270`).
The strip's Rotate button, Device, Rotate To and the MCP tool `set_orientation` send them. Android has no API for an
app to turn another app's screen, and the accessibility service cannot do it, so the app sets
`Settings.System.ACCELEROMETER_ROTATION` to `0` and `USER_ROTATION` to the side. That needs "Modify system settings"
(`WRITE_SETTINGS`), which the person allows once: the Control from the Mac card shows **Allow Rotation** until it is
allowed, and a `rotate` without it opens that settings page on the phone and answers with an error that says so. The
answer comes about 0.9 s later, once the screen had time to turn; if it did not (the app in front keeps its own
orientation, or the phone has no upside down), both settings are put back and the error says "This app doesn't
rotate." Auto-rotate as the person had it is remembered at the first turn and given back when the Mac turns the phone
back to portrait. Rotating does not need the accessibility service on the phone, but the Mac sends it only while
control is on.

### inputText (0x63)

Types into the focused text field (tap the field first). `text` is inserted at the cursor (replacing the selection);
with `"replace": true` it replaces the whole content. With `"submit": true` the keyboard's action key is pressed
afterwards (Enter, Search, Send). A newline inside `text` is inserted as is (multi-line fields); to press Enter use
`submit`. Answered with `controlResult`; errors: no focused field, not a text field, the field refused the text.

### getUITree (0x64) and uiTree (0x66)

The accessibility tree of every window on the screen, top window first, for agents. `maxNodes` defaults to 1500;
`truncated` says when nodes were left out. Only nodes visible to the person are listed.

```json
{
  "id": 6, "nodeCount": 42, "orientation": 1, "screenHeightPoints": 800.0, "screenWidthPoints": 360.0, "truncated": false,
  "windows": [
    {"active": true, "layer": 2, "type": "application", "title": "Settings", "root": {
      "bounds": {"h": 800.0, "w": 360.0, "x": 0.0, "y": 0.0}, "className": "FrameLayout", "packageName": "com.android.settings",
      "children": [
        {"bounds": {"h": 48.0, "w": 328.0, "x": 16.0, "y": 120.0}, "className": "TextView", "clickable": true, "text": "Wi-Fi",
         "viewId": "title"}
      ]}}
  ]
}
```

- `bounds` are dp in the current orientation; the centre is `x + w/2`, `y + h/2`, ready for a tap gesture.
- Node fields (left out when false or empty): `text`, `contentDescription`, `hint`, `viewId` (without the package
  prefix), `className` (simple name), `packageName` (window roots only), `clickable`, `longClickable`, `checkable`,
  `checked`, `editable`, `focused`, `scrollable`, `selected`, `children`; `enabled` appears only as `false`.
- Window `type`: `application`, `keyboard`, `system`, `accessibilityOverlay`, `splitScreenDivider`,
  `magnificationOverlay` or `other`.
- With control off, `uiTree` has `"error"` and no windows.

### controlState (0x67)

Sent by the app when its connection is ready and whenever the accessibility service is turned on or off or screen
sharing starts or stops: `{"accessibility": true, "screenSharing": false}`.

## What the Mac needs (phase 2)

- Accept `"deviceFamily": "android"` in `DeviceInfo` (today the decoding fails), draw a plain rounded-rectangle device
  with `displayCornerRadius`, and skip CoreDevice for Android devices.
- Treat Android frames as upright (orientation byte `1`) and size the window from `videoConfig`.
- Route window input to `touch` (`0x60`), toolbar buttons to `globalAction` (Home, Back, Recents), and keyboard typing to
  `inputText`.
- MCP tools for Android: `tap`, `double_tap`, `long_press`, `swipe` as `gesture`; `type_text` as `inputText` (`\n` at the
  end as `submit`); `system_action` and `press_button home` as `globalAction` (`app_switcher` is `recents`,
  `notification_center` is `notifications`, `control_center` is `quickSettings`, `lock` is `lockScreen`); `get_ui_tree`
  from `getUITree` (real elements, not text recognition); `tap_element` can match `text`, `contentDescription` and
  `viewId`; `start_screen_share` sends `openBroadcastPicker` and waits for the broadcast `hello`; `screenshot` from the
  live stream.
- Show "Turn on control on the phone" while `controlState.accessibility` is false.

## Test vectors

`Android/app/src/test` checks every layout here and these values made with CryptoKit on the Mac:

- Approval number: device nonce 16 bytes of `01`, Mac nonce 16 bytes of `02`: `040554`; nonces `00` to `0f` and `10`
  to `1f`: `705918`; 16 bytes of `ff` and 16 bytes of `00`: `119354` (the last two from Python's hashlib).

- Key: token `0123456789abcdef`, salt bytes `00` to `1f`, device `6F1C-DEVICE`, role `broadcast`:
  `4852fddc68fa1a8f7abf0a0f3f4ee4ba76c2e3880dd82566a18c526d1845799d`.
- Datagram (channel 1, keyframe, session 42, frame 7, piece 1 of 3, capture 1000000 µs, payload `aabbcc`):
  `d70101010000002a000000070001000300000000000f4240aabbcc828cbaf6f24f8f600451623d788c0f3f`.
