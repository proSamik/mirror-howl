# Fast touch through CoreDevice HID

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
| Same tap through WebDriverAgent | 1200 to 1450 ms |

## How it works

Everything runs inside the Mac app (`Apps/MirrorMac/CoreDeviceHID.swift`), one `CoreDeviceHID` per device. The
protocol knowledge comes from pymobiledevice3 (GPL-3.0, credited in NOTICE); the pure parts live in MirrorKit and are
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
up to 60 s. Logs: Console, subsystem `DeviceMirroring`, category `input` ("fast touch ready for iPad: tunnel 155 ms,
service 60 ms", "input tap via coredevice in 31 ms").

### Live touch

With fast touch ready, the window streams the mouse as a live finger, like iPhone Mirroring: mouse down sends `down`,
drags send `move` (at most 120 a second, the newest always sent), mouse up sends `up` at the release point. Speed and
lift-off velocity are the real ones, so paging scroll views (carousels) flip, and holding the mouse still holds the
finger (a long press happens by itself). A click that moved less than 4 points lifts where it went down. Option-drag
still drags the picture out. A two-finger trackpad scroll becomes a touch drag (down at the pointer, the accumulated
deltas, up when the fingers lift; momentum events are ignored, the device makes its own); a mouse wheel moves about
40 points a line. There is no HID scroll: the universal HID service takes scroll reports only during a media session.
Without fast touch, clicks, holds and drags are classified after mouse up and sent through the Agent Bridge as before.

While a device window is key the Mac pings the device every 5 s (the universal HID service's list of surfaces, about
45 ms). No answer within 0.7 s means the tunnel is half dead: it is reopened ahead of anything queued. Tap, button and
path requests time out after 1 s (plus the gesture's own length) and fall back to the Agent Bridge.

Positions are 0...1 in the panel's native portrait orientation. The Mac converts from device points in the current
orientation (`NativeTouch.normalized` in MirrorKit, tested for all four orientations against the mapping verified on
the iPad). The Mac app finds the hardware UDID with `xcrun devicectl list devices --json-output`, matching the model
identifier the device reports.

The Mac app routes touches and buttons through fast touch when it is ready (`CompositeBridge`), and falls back to the
Agent Bridge (WebDriverAgent) otherwise. Text input, the element tree, rotation, clipboard and starting sharing stay on
WebDriverAgent: keyboard input through HID needs the universal HID service, which only accepts reports while a media
session is open.

Risks: these are private, undocumented services; Apple can change them in any release, and then fast touch reports
that it can't reach the device while input falls back to the Agent Bridge. Keyboard and scroll through the universal HID
service need a media session (or `viewdevicescreen` replacing ReplayKit, which would open one anyway).
