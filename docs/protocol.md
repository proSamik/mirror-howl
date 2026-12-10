# Wire protocol (version 1)

This is how the iPhone or iPad ("the device") talks to the Mac. It is small on purpose. The code is in
`MirrorKit/Sources/MirrorKit/WireProtocol.swift`, and the tests in `MirrorKit/Tests` show every message.

## Finding the Mac

- The Mac app advertises a Bonjour service of type `_devmirror._tcp`. The service name is the Mac's name.
- The device app browses for `_devmirror._tcp`. The device app and the broadcast extension both list it in
  `NSBonjourServices` and have an `NSLocalNetworkUsageDescription`, as Apple's TN3179 requires.
- After pairing, the device also remembers the Mac's last IP address and port, and tries them if the
  Bonjour lookup fails.

Everything is plain TCP on the local network. Nothing goes through the internet.

## Connections

The device opens up to two TCP connections to the Mac:

| Opened by               | Role        | Carries                                  |
|-------------------------|-------------|------------------------------------------|
| The device app          | `app`       | pairing, device info, camera (channel 2), files (channel 3) |
| The broadcast extension | `broadcast` | device info, screen (channel 1)          |

They are separate because the broadcast extension is its own process. The Mac groups connections by `deviceId`.

## Frames

Every message is one frame, laid out in this order:

| Field   | Size    | Meaning                                  |
|---------|---------|------------------------------------------|
| length  | 4 bytes | unsigned, big-endian                     |
| type    | 1 byte  | message type, see the table below        |
| channel | 1 byte  | channel, see the table below             |
| payload | rest    | depends on the type                      |

- `length` counts the type byte, the channel byte and the payload. So `length = payload size + 2`.
- The largest allowed `length` is 8 MiB. A bigger value closes the connection.
- All integers are big-endian.

Channels:

| Id | Name    | Used for                        |
|----|---------|---------------------------------|
| 0  | control | hello, pairing, info, ping      |
| 1  | screen  | screen video (config + frames)  |
| 2  | camera  | camera video (config + frames)  |
| 3  | file    | file transfers, both ways       |

Message types:

| Type   | Name          | Direction   | Payload                     |
|--------|---------------|-------------|-----------------------------|
| `0x01` | hello         | device to Mac | JSON `Hello`                |
| `0x02` | pairRequest   | device to Mac | JSON `PairRequest`          |
| `0x03` | pairResult    | Mac to device | JSON `PairResult`           |
| `0x04` | authResult    | Mac to device | JSON `AuthResult`           |
| `0x10` | videoConfig   | device to Mac | binary, see below           |
| `0x11` | videoFrame    | device to Mac | binary, see below           |
| `0x20` | deviceInfo    | device to Mac | JSON `DeviceInfo`           |
| `0x30` | ping          | both        | 8 bytes, sender's monotonic clock in µs |
| `0x31` | pong          | both        | the ping payload, then 8 bytes: the answerer's monotonic clock in µs |
| `0x40` | goodbye       | both        | JSON `Goodbye`, then close  |
| `0x41` | stopBroadcast | Mac to device | JSON `Goodbye`: the extension ends the broadcast |
| `0x42` | cameraCommand | Mac to device | JSON `CameraCommand` |
| `0x43` | cameraStatus  | device to Mac | JSON `CameraStatus` |
| `0x44` | requestKeyframe | Mac to device | no payload; resend config and a keyframe on this channel |
| `0x45` | cameraCapabilities | device to Mac | JSON `CameraCapabilities`: what the active camera can do, and its settings |
| `0x46` | cameraSettings | Mac to device | JSON `CameraSettings`: a change (only the fields set); answered with `cameraCapabilities` |
| `0x47` | connectionMode | Mac to device | JSON `ConnectionPreference` `{"mode": "direct"}` or `"router"`: the Mac's Connection setting changed |
| `0x48` | udpOffer      | Mac to device | JSON `UDPOffer` `{"port", "salt", "sessionId"}`: send video over UDP (see below) |
| `0x49` | udpReady      | Mac to device | none: a signed UDP datagram arrived, send video over UDP now |
| `0x4A` | videoFeedback | Mac to device | JSON `VideoFeedback` `{"channel", "lossPercent", "received"}`, every second while UDP video flows |
| `0x4B` | extensionStatus | Broadcast extension to Mac | JSON `ExtensionStatus` `{"paused"}` when ReplayKit pauses or resumes (device locked), `{"memoryMB", "peakMB"}` every 5 s |
| `0x4C` | openBroadcastPicker | Mac to device app | none: open the broadcast picker (the app is in front) |
| `0x4D` | appState      | device app to Mac | JSON `AppState` `{"inFront": true}` |
| `0x50` | fileBegin     | both        | JSON `FileBegin`            |
| `0x51` | fileChunk     | both        | u32 transfer id, then bytes |
| `0x52` | fileEnd       | both        | JSON `FileEnd`              |
| `0x53` | fileAck       | both        | JSON `FileAck` (receiver to sender) |
| `0x54` | fileCancel    | both        | JSON `FileEnd`: the sender gave up |

An unknown type or channel closes the connection.

## Pairing

1. On the Mac, the user clicks **Pair New Device**. The Mac shows a random 6-digit code. The code works once,
   expires after 5 minutes, and stops working after 5 wrong tries.
2. On the device, the user picks the Mac and types the code. The device app connects and sends `pairRequest`:

   ```json
   {"protocolVersion": 1, "deviceId": "6F1C...", "deviceName": "iPad", "code": "042917"}
   ```

3. The Mac answers `pairResult`:

   ```json
   {"ok": true, "token": "64 hex characters", "macName": "Studio Mac"}
   ```

   or `{"ok": false, "error": "Wrong code. ..."}` and closes the connection.
4. The device keeps the token in its App Group, so the broadcast extension can use it. The Mac keeps the list of
   paired devices (id, name, token). After a successful pairing, the same connection is trusted and stays open.

`deviceId` is a random UUID the device makes once and keeps in the App Group.

## Hello

Every later connection starts with `hello`:

```json
{"protocolVersion": 1, "deviceId": "6F1C...", "deviceName": "iPad", "token": "...", "role": "broadcast"}
```

The Mac answers `authResult` `{"ok": true, "macName": "...", "connection": "direct"}` (`connection` is the Mac's
Connection setting, `direct` or `router`). If the token or the protocol version is wrong it answers
`{"ok": false, "error": "..."}` and closes. Before a connection is trusted, the Mac ignores everything except
`hello` and `pairRequest`.

## Device info

Sent by the app after it connects, and by the broadcast extension whenever the orientation or the frame size changes.

```json
{
  "deviceId": "6F1C...", "name": "iPad", "model": "iPad16,3", "systemName": "iPadOS", "systemVersion": "26.1",
  "screenWidthPoints": 1032, "screenHeightPoints": 1376,
  "screenWidthPixels": 2064, "screenHeightPixels": 2752,
  "scale": 2, "orientation": 1,
  "appBundleId": "com.yourname.MirrorPad", "deviceFamily": "ipad", "displayCornerRadius": 18
}
```

- Sizes are for the screen held upright (portrait).
- `orientation` uses the `CGImagePropertyOrientation` numbers that ReplayKit attaches to each frame:
  `1` upright, `3` upside down, `6` turn 90° clockwise to look upright, `8` turn 90° counter-clockwise.
- `appBundleId` lets the Mac bring the device app to the front (CoreDevice app service). Older apps also send
  `wifiAddress`; the Mac ignores it.
- `displayCornerRadius` is the screen's real corner radius in points, so the Mac window has the exact shape.
- `deviceFamily` is `iphone` or `ipad`. Older apps leave it out; the Mac then uses the model (`iPhone...` is an iPhone).
- On iOS 27 the broadcast buffers can arrive already rotated and marked upright, so the Mac takes the real interface
  orientation from SpringBoard (CoreDevice, see docs/coredevice-hid.md) when it needs it (camera dot, Dynamic Island).

## Video

The screen uses HEVC from the hardware encoder when it can start, else H.264 (the config says which); the camera uses
H.264. Both use the hardware encoder: real time, no B-frames, a keyframe at least every
2 seconds. The screen is scaled so its long edge is at most 1920 pixels (the broadcast extension must stay under
about 50 MB of memory). The camera is at most 1280 pixels.

### videoConfig

Sent before the first frame and every time the parameter sets change.

```
u32 width | u32 height | u8 count | count x (u16 length | parameter set bytes) | u8 codec
```

Parameter sets have no start codes: H.264 SPS then PPS; HEVC VPS, SPS, PPS. `codec` is 0 for H.264 and 1 for HEVC; it
is last so a config without it reads as H.264.

### videoFrame

```
u64 pts (microseconds) | u8 flags | u8 orientation | AVCC data
```

- `pts` is the capture time on the device's monotonic clock, in µs. With the clock offset from ping/pong (the sample
  with the smallest round trip), the Mac computes glass-to-glass latency.
- `flags` bit 0 is set for keyframes (IDR).
- `orientation` is the same number as in device info.
- AVCC data is one or more NAL units, each preceded by its length as a 4-byte big-endian integer. This is
  exactly what VideoToolbox produces, so the device sends it as is.

### Back pressure

The device never queues video. When more than 3 MB are waiting to be sent, it drops frames that are not keyframes
and asks the encoder for a keyframe. The Mac ignores frames until it has a config and a keyframe.

### Resyncing

The Mac sends `requestKeyframe` on the screen or camera channel when a connection starts and whenever a frame arrives
that it cannot decode yet (no config, or waiting for a keyframe), at most once a second per channel. The device
answers by sending the config and a keyframe again. This covers a Mac that relaunched while the device kept sharing.

## Screen sharing control

The Mac sends `stopBroadcast` `{"reason": "Sharing was stopped from the Mac."}` on the broadcast connection. The
extension ends the broadcast with that message.

Starting a broadcast needs the system sheet. The Mac brings the device app to the front, then sends `openBroadcastPicker`
on the app connection; the app opens its broadcast picker as a tap on its button would (Device Mirroring is preselected),
and the Mac taps the sheet's Start Sharing (see docs/mcp-tools.md, start_screen_share). The app sends `appState`
`{"inFront": true}` when it connects and whenever it comes to the front or goes to the background (a system sheet or
alert over it still counts as in front), so the Mac knows whether to go back to another app afterwards.

On the device, the app's Start Sharing button opens the same sheet. The broadcast extension writes whether it is sharing
to the App Group (`broadcasting`) and posts the Darwin notification `<app group>.broadcastChanged`; the app's button
reads it and says Stop Sharing while it is on. Stop Sharing posts `<app group>.stopBroadcast`, and the extension ends
the broadcast ("Sharing stopped on the iPad."). iOS then shows its own "Live Broadcast ... has stopped" alert; an
extension cannot end a broadcast without it.

## Camera

The camera is off until asked. The Mac sends `cameraCommand` on the app connection:

```json
{"on": true, "position": "front"}
```

The app answers `cameraStatus` `{"on": true, "position": "front"}`, or with `"error"` (for example when camera access
is off). It also sends `cameraStatus` when the camera changes on the device. Camera video is never mirrored on the
wire; the Mac mirrors only its own preview of the front camera.

## Files

Files go both ways on channel 3 of the app connection, up to 2 GB each, in 256 KB chunks:

1. `fileBegin` `{"transferId": 7, "name": "photo.png", "size": 700000, "contentType": "public.png"}`
2. `fileChunk` frames: u32 transfer id, then the bytes, in order.
3. `fileEnd` `{"transferId": 7}`.
4. The receiver answers `fileAck` `{"transferId": 7, "ok": true, "savedName": "photo.png"}` or `{"ok": false, "error": "..."}`.

The sender waits until the network takes each chunk before reading the next, so memory use stays flat. If it gives
up, it sends `fileCancel`. The receiver writes to a hidden partial file and renames it only when every byte arrived;
names are cleaned (no folders, no hidden files) and never overwrite an existing file ("photo 2.png").
The Mac saves into `~/Downloads/Device Mirroring`; the device saves into Documents/Received (visible in Files).

## Keep-alive and clocks

The Mac sends `ping` every 2 seconds (the first after 0.5 s) and closes a connection that has sent nothing for 20
seconds. The device answers with `pong`, adding its own clock.

## Network

TCP with no Nagle delay, keep-alive after 5 s idle, and a 6 s connect timeout. The Mac advertises and accepts over
the Wi-Fi network and peer-to-peer Wi-Fi (AWDL, like Continuity).

With the Connection setting on Direct (the default), the device first connects to the Bonjour service with every
non-peer-to-peer interface prohibited, so the connection can only use AWDL (iOS otherwise picks the router when both
share a network, and the iPhone's Wi-Fi power save then adds jitter). If that is not ready in 3 s it connects
normally, and tries peer-to-peer again every 60 s. A background try opens a second connection and sends the same
`hello`; the Mac attaches it as the newer connection for that role (keeping the picture and asking for a keyframe),
the device moves to it and closes the old one a second later. With Router, the device connects without peer-to-peer.
The logs, the Debug overlay and Settings say which path is used ("Direct (peer-to-peer)" or "Wi-Fi router").

## Video over UDP

TCP stays the control connection (and the fallback). After `authResult` (or `pairResult`) the Mac sends `udpOffer`:
its UDP port, a random 32-byte salt (base64) and a session id. Both sides derive the signing key with
HKDF-SHA256(token, salt, info `devmirror-udp-v1|<deviceId>|<role>`). The device opens UDP to the Mac's address on the
same interface as the TCP connection (so peer-to-peer stays peer-to-peer) and sends signed probe datagrams every
200 ms. The first valid datagram makes the Mac answer `udpReady` on TCP; from then on video frames go over UDP. No
`udpReady` within 3 s (UDP blocked): video stays on TCP.

Datagrams are at most 1200 bytes:

| Bytes | Field |
|-------|-------|
| 1 | magic `0xD7` |
| 1 | version `1` |
| 1 | channel (1 screen, 2 camera) |
| 1 | flags: bit 0 keyframe, bit 1 probe |
| 4 | session id |
| 4 | frame number (per channel, from 1) |
| 2 | fragment index |
| 2 | fragment count |
| 8 | capture time, µs, device clock |
| n | payload: a piece of one encoded frame (`videoConfig` or `videoFrame`, as on TCP) |
| 16 | HMAC-SHA256 tag over everything before it, cut to 16 bytes |

Datagrams that are not signed with the session's key are dropped. Nothing is retransmitted. The Mac reassembles
frames; a frame is lost when a piece is still missing 30 ms after its first piece, when a newer frame starts, or when
none of it arrived (a gap in frame numbers). After a loss the Mac drops frames until a keyframe and sends
`requestKeyframe` on TCP (at most every 300 ms). Video configs go over both TCP and UDP, so a config arrives in order
with its keyframe.

Every second the Mac sends `videoFeedback` per channel. The device lowers the bit rate by 20% when loss is above 2%,
and raises it by 10% after 5 s without loss. If the Mac reports nothing received twice, or no feedback comes for 2.5 s,
the device goes back to TCP and sends a keyframe. Moving to another path (peer-to-peer) gets a new offer. The Mac logs
latency p50 and p95 per transport, and the Debug overlay shows which one the screen uses.

## Versioning

`protocolVersion` is in `hello` and `pairRequest`. The Mac refuses versions it does not speak, with a message that
says to update both apps. New message types get new numbers; existing layouts do not change within a version.
