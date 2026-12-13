# Fast touch and the other CoreDevice services

iOS and iPadOS 27 expose developer services for input over CoreDevice, the same ones Xcode's Device Hub uses:
`com.apple.coredevice.feature.remote.hid.digitizer`, `.hid.button`, `.hid.keyboard`, `.hid.scroll`, `.universalhid`
(and `viewdevicescreen`, an HEVC stream). The device side is `dtuhidd` from the Developer Disk Image. They are
reached through the RemotePairing tunnel that `remoted` / `remotepairingd` keep open to paired devices, over Wi-Fi too,
without root.

Measured over Wi-Fi on an iPad Pro 11" (M4) and an iPhone, iOS/iPadOS 27.2.1, inside the Mac app:

| Step | Time |
|------|------|
| Open the tunnel (remotepairingd, socket table, RSD handshake) | 140 to 250 ms, once |
| Open `com.apple.coredevice.hid.indigo` | 45 to 110 ms, once |
| Button down and up (50 ms hold) | 50 to 54 ms |
| Tap with a 30 ms hold | 30 to 33 ms |
| Reopen after the connection dropped | 220 to 550 ms |

## How it works

Everything runs inside the Mac app (`Apps/MirrorHowlMac/CoreDeviceHID.swift`), one `CoreDeviceHID` per device. The
protocol knowledge comes from pymobiledevice3 (GPL-3.0, credited in NOTICE); the pure parts live in MirrorHowlKit and are
tested byte for byte against what pymobiledevice3 sends.

1. **Tunnel** (`CoreDeviceTunnel.swift`). libxpc to `com.apple.CoreDevice.remotepairingd`: a `BrowseRequest` lists
   paired devices with a per-device XPC endpoint; on it, `InitiatePairingCommand` (code 1002 means already paired) and
   `CreateAssertionCommand` return the tunnel's IPv6 address and an assertion that keeps macOS's tunnel up until
   `ReleaseAssertionRequest`. No root, no Xcode window.
2. **RSD port.** remoted's own TCP connection to that address, from `sysctl -b net.inet.tcp.pcblist_n` (parsed by
   `CoreDeviceProtocol.socketTable`, the process checked with `proc_pidpath`). Since macOS 27 the table shows other
   processes' sockets only to a binary whose ancestors are all Apple or Developer ID signed, so sysctl runs orphaned
   (its only ancestor is launchd); `nettop` is the fallback.
3. **RemoteXPC** (`XPCWire.swift`, `RemoteXPCStream.swift`, `RemoteXPCConnection.swift`). Plain TCP (Network.framework,
   no Nagle delay) carrying HTTP/2 with XPC messages: the opening frames in devicectl's order, message ids 0, 1, 3,
   5..., flow control both ways, settings and ping acknowledgements.
4. **RSD handshake.** Sent with the host remoted's UUID (`remotectl dumpstate`): iOS 27.2 closes every service it
   advertised when a peer on the tunnel comes back with another one. The answer lists each service and its port.
5. **Indigo HID.** `IndigoDigitizerEvent` (x and y 0...1, start, position or end, edge, main screen) and
   `IndigoButtonEvent` (usage page and code, down or up) on `com.apple.coredevice.hid.indigo`. They have no answer, so
   pings use `com.apple.coredevice.hid.universalhidservice`, opened in the background.

| Request (Swift) | Meaning |
|-----------------|---------|
| `tap(nx:ny:hold:)` | One finger down and up |
| `path(_:edge:)` | One finger along a timed path (edge 1 top, 2 left, 3 bottom, 4 right) |
| `button(_:hold:)` | A HID consumer button (0x40 Menu/home, 0x30 Power/lock, 0xE9/0xEA volume) |
| `stream(["op": "down", "touch": 1, "x": 0.5, "y": 0.9, "edge": 3])` | Live touch: finger down (no answer) |
| `stream(["op": "move", "touch": 1, "x": 0.5, "y": 0.6])` | Live touch: finger moves (no answer) |
| `stream(["op": "up", "touch": 1, "x": 0.5, "y": 0.4])` | Live touch: finger up (no answer) |
| `stream(["op": "cancel", "touch": 1])` | Live touch: lift at the last position (no answer) |
| `checkAlive()` | A real round trip to the device; reopens the tunnel when it gets no answer |

Requests run in order on one worker; when moves back up (a slow tunnel), only the newest move of a touch is sent. When
a send fails (Wi-Fi dropped, the Mac slept), the tunnel is opened again once and the event retried; a move becomes a
down there, because the device forgot the finger. Opening fails: the status says why and it retries after 2, 4, 8 ...
up to 60 s. Logs: Console, subsystem `MirrorHowl`, category `input` ("fast touch ready for iPad: tunnel 155 ms,
service 60 ms", "input tap via coredevice in 31 ms").

### Live touch

With fast touch ready, the window streams the mouse as a live finger, like iPhone Mirroring: mouse down sends `down`,
drags send `move` (at most 120 a second, the newest always sent), mouse up sends `up` at the release point. Speed and
lift-off velocity are the real ones, so paging scroll views (carousels) flip, and holding the mouse still holds the
finger (a long press happens by itself). A click that moved less than 4 points lifts where it went down. Option-drag
still drags the picture out. A two-finger trackpad scroll becomes a touch drag (down at the pointer, the accumulated
deltas, up when the fingers lift; momentum events are ignored, the device makes its own); a mouse wheel moves about
40 points a line. There is no HID scroll: the universal HID service takes scroll reports only during a media session.
Until fast touch is ready, clicks, holds and drags are classified after mouse up and sent as whole gestures once it is.

While a device window is key the Mac pings the device every 5 s (the universal HID service's list of surfaces, about
45 ms). No answer within 0.7 s means the tunnel is half dead: it is reopened ahead of anything queued. Tap, button and
path requests time out after 1 s (plus the gesture's own length) and report that fast touch did not answer.

Positions are 0...1 in the panel's native portrait orientation. The Mac converts from device points in the current
orientation (`NativeTouch.normalized` in MirrorHowlKit, tested for all four orientations against the mapping verified on
the iPad). The Mac app finds the hardware UDID with `xcrun devicectl list devices --json-output`, matching the model
identifier the device reports (`CoreDeviceMatch` in MirrorHowlKit). When several devices have that model, only an exact
name that singles one out counts; otherwise fast touch stays off and says why, never the first of the list. The RSD
handshake's peer info carries the device's own `UniqueDeviceID`: a tunnel whose device says another UDID is refused,
so input can only reach the device it was meant for. Every input line in the log (`input tap to iPad (UDID) via
coredevice`) names the device and its UDID.

The quick Start tap on the sharing sheet (a remembered spot, tapped without reading the screen) needs the device app's
report that the sheet is up, made during this start and at most 1 s old at the moment of the tap, with the app in front
(`QuickSheetGuard`). The report is dropped when the app leaves the front. Otherwise the flow reads the screen and taps
only a Start button it sees.

## Keyboard

Text and shortcuts are `IndigoButtonEvent`s on the HID keyboard usage page (0x07) through the same Indigo service:
modifiers down (0xE1 Shift, 0xE3 Command...), the key down, a 12 ms hold, the key up, the modifiers up, then 8 ms.
Measured on iPadOS and iOS 27.2: they type into the focused field with no media session (the universal HID service's
virtual keyboard needs one). 25 characters take about 0.6 s. The device reads the keys with its hardware keyboard
layout, so `HIDKeyboard` in MirrorHowlKit maps text with the US layout and refuses other characters with a message (paste
them instead).

## The other services

`Apps/MirrorHowlMac/CoreDeviceServices.swift` uses the tunnel fast touch keeps open. Each request opens its own connection
to the service's port (from the RSD answer) and closes it after the answer. The messages are in MirrorHowlKit's
`CoreDeviceRequests.swift`, tested byte for byte against pymobiledevice3.

| Need | Service | Request | Time (iPad, Wi-Fi) |
|------|---------|---------|--------------------|
| Open an app or bring it forward | `com.apple.coredevice.appservice` | `launchapplication`, `terminateExisting` false | 150 to 270 ms |
| Installed apps | `com.apple.coredevice.appservice` | `streamapplist` (side channel), with `listprocesses` for "running" | 150 to 500 ms |
| Screenshot | `com.apple.coredevice.screencaptureservice` | `capturescreenshot` (PNG, upright) | 0.3 s; 1 to 5 s on iPhone |
| Clipboard | `com.apple.coredevice.pasteboardservice` | `PULL` (first type of each item only), `SET` | 150 ms |
| Lock state | `com.apple.mobile.notification_proxy.remote` | `GetNotificationState` of `com.apple.springboard.lockstate` (iOS 27.2) | 50 ms |
| Interface orientation | `com.apple.springboardservices.shim.remote` | lockdown plists: `RSDCheckin`, then `getInterfaceOrientation` | 15 to 100 ms |
| Device orientation | `com.apple.coredevice.deviceinfo` | `getdisplayinfo` | 90 to 190 ms |
| Rotate | `com.apple.coredevice.devicecontrol` | `OrientationRequest` rotate left or right (turns even with Rotation Lock on; an iPhone 16 on iOS 27.2.1 ignores it and answers with its unchanged orientation) | 180 ms |

CoreDevice's own `getlockstate` answers "not implemented" on iOS 27.2, hence the notification state. While a device is
connected the Mac asks for the lock state and the interface orientation every 5 s (10 s while the user is clicking),
and for the orientation again when the picture turns between portrait and landscape.

Risks: these are private, undocumented services; Apple can change them in any release, and then fast touch reports
that it can't reach the device. Scroll through the universal HID service needs a media session (or `viewdevicescreen`
replacing ReplayKit, which would open one anyway).
