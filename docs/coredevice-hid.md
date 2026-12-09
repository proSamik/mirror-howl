# Fast touch through CoreDevice HID

iOS and iPadOS 27 expose developer services for input over CoreDevice, the same ones Xcode's Device Hub uses:
`com.apple.coredevice.feature.remote.hid.digitizer`, `.hid.button`, `.hid.keyboard`, `.hid.scroll`, `.universalhid`
(and `viewdevicescreen`, an HEVC stream). The device side is `dtuhidd` from the Developer Disk Image. They are
reached through the RemotePairing tunnel that `remoted` / `remotepairingd` keep open to paired devices, over Wi-Fi too,
without root.

Measured on an iPad Pro 11" (M4), iPadOS 27.2.1, over Wi-Fi:

| Step | Time |
|------|------|
| Open the native tunnel (`NativeRemotedTunnel`) | 271 ms, once |
| Open `com.apple.coredevice.hid.indigo` | 62 ms, once |
| Button down and up | 0.2 to 0.6 ms |
| Tap with a 30 ms hold | about 32 ms (64 ms the first time) |
| Same tap through WebDriverAgent | 1200 to 1450 ms |

## Phase 1 (shipping): the Python helper

`helper/devicemirroring-hid.py` runs per device, started by the Mac app, using pymobiledevice3 (GPL-3.0, pinned to
11.72.1) from its own virtual environment (`scripts/install-hid-helper.sh`). It keeps the tunnel and the Indigo HID
service open and speaks newline-delimited JSON on stdin and stdout:

| Request | Meaning |
|---------|---------|
| `{"id":1,"op":"tap","x":0.5,"y":0.5,"hold":0.03}` | One finger down and up |
| `{"id":2,"op":"path","points":[[x,y,ms],...],"edge":0}` | One finger along a timed path (edge 1 top, 2 left, 3 bottom, 4 right) |
| `{"id":3,"op":"button","page":12,"code":233,"hold":0.05}` | A HID consumer button (0x40 Menu/home, 0x30 Power/lock, 0xE9/0xEA volume) |
| `{"id":4,"op":"ping"}` | A real round trip to the device (the universal HID service's list of surfaces). `"error":"stale"` when the tunnel is half dead; the helper then reconnects |
| `{"op":"down","touch":1,"x":0.5,"y":0.9,"edge":3}` | Live touch: finger down (no reply) |
| `{"op":"move","touch":1,"x":0.5,"y":0.6}` | Live touch: finger moves (no reply) |
| `{"op":"up","touch":1,"x":0.5,"y":0.4}` | Live touch: finger up (no reply) |
| `{"op":"cancel","touch":1}` | Live touch: lift at the last position (no reply) |

Replies are `{"id":1,"ok":true,"ms":31.8}` or `{"id":1,"ok":false,"error":"..."}`. Events: `{"event":"ready",
"tunnel_ms":271,"service_ms":62}`, `{"event":"error","error":"..."}` or `{"event":"reconnected","ms":300,"reason":"..."}`.

Requests run in order on one queue; when moves back up (a slow tunnel), only the newest move of a touch is sent. Pings
run beside the queue. `--stub SECONDS` runs without a device and prints each HID event with its time
(`helper/test_hid_helper.py` uses it).

### Live touch

With fast touch ready, the window streams the mouse as a live finger, like iPhone Mirroring: mouse down sends `down`,
drags send `move` (at most 120 a second, the newest always sent), mouse up sends `up` at the release point. Speed and
lift-off velocity are the real ones, so paging scroll views (carousels) flip, and holding the mouse still holds the
finger (a long press happens by itself). A click that moved less than 4 points lifts where it went down. Option-drag
still drags the picture out. A two-finger trackpad scroll becomes a touch drag (down at the pointer, the accumulated
deltas, up when the fingers lift; momentum events are ignored, the device makes its own); a mouse wheel moves about
40 points a line. pymobiledevice3 has no HID scroll without a media session. Without fast touch, clicks, holds and drags
are classified after mouse up and sent through the Agent Bridge as before.

While a device window is key the Mac pings the helper every 5 s. No answer within 1 s restarts the helper at once;
"stale" means the helper is already reopening its tunnel. Tap, button and path requests time out after 1 s (plus the
gesture's own length) and fall back to the Agent Bridge.

Positions are 0...1 in the panel's native portrait orientation. The Mac converts from device points in the current
orientation (`NativeTouch.normalized` in MirrorKit, tested for all four orientations against the mapping verified on
the iPad). The Mac app finds the hardware UDID with `xcrun devicectl list devices --json-output`, matching the model
identifier the device reports.

The Mac app routes touches and buttons through this helper when it is ready (`CompositeBridge`), and falls back to the
Agent Bridge (WebDriverAgent) otherwise. Text input, the element tree, rotation, clipboard and starting sharing stay on
WebDriverAgent: keyboard input through HID needs the universal HID service, which only accepts reports while a media
session is open (pymobiledevice3's `touch_session`).

## Phase 2 (design only): native Swift

Goal: the same input path inside the Mac app, with no Python.

1. **Tunnel.** Ask `remotepairingd` for the device's tunnel the way `NativeRemotedTunnel` does: an XPC connection to
   the RemotePairing service, request a tunnel (assertion) for the device identifier, receive the tunnel's local
   address and the RemoteServiceDiscovery (RSD) port. Hold the assertion for as long as the device window is open;
   release it on close.
2. **RSD handshake.** Connect to the RSD port over the tunnel (HTTP/2 framing carrying RemoteXPC messages), read the
   service list (`com.apple.coredevice.hid.indigo` with its port).
3. **RemoteXPC.** A small encoder and decoder for the XPC wire format (dictionaries, strings, uint64, data, arrays)
   over HTTP/2 streams, enough for request messages with `messageType`, `payload` and `featureIdentifier`.
4. **Indigo messages.** `IndigoButtonEvent` (`state`, `usagePage`, `usageCode`) and `IndigoDigitizerEvent` (x and y as
   0...1, event type start/position/end, optional second finger, edge, target screen), as pymobiledevice3's
   `build_digitizer_event` builds them.
5. **Swift shape.** A `CoreDeviceHIDInjector: TouchInjector` actor in the Mac app replaces `HIDHelper`; `CompositeBridge`
   stays the same. Reconnect on tunnel loss, report readiness, log per-event times.
6. **Keyboard and scroll.** The universal HID service (`create_keyboard_service`, keyboard and scroll reports) once a
   media session can be held cheaply (or `viewdevicescreen` replaces ReplayKit, which would open that session anyway).

Risks: these are private, undocumented services; Apple can change them in any release. The Python helper keeps working
as long as pymobiledevice3 follows those changes, which is why phase 1 ships first.
