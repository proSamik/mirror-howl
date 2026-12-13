# Wire protocol (version 1)

This is how the iPhone or iPad ("the device") talks to the Mac. It is small on purpose. The code is in
`MirrorHowlKit/Sources/MirrorHowlKit/WireProtocol.swift`, and the tests in `MirrorHowlKit/Tests` show every message.

## Finding the Mac

- The Mac app advertises a Bonjour service of type `_devmirror._tcp`. The service name is the Mac's name; the TXT
  record has `id`, the Mac's id (see Pairing link).
- The device app browses for `_devmirror._tcp`. The device app and the broadcast extension both list it in
  `NSBonjourServices` and have an `NSLocalNetworkUsageDescription`, as Apple's TN3179 requires.
- After pairing, the device also remembers the Mac's last IP address and port, and tries them if the
  Bonjour lookup fails. The Mac listens on port 48301 when it is free (any free port otherwise), so the remembered
  port stays right across relaunches.

## Finding devices (not paired yet)

While the device app is open and not paired, it advertises `_mirrorhowl-dev._tcp` (the service name is the device's
name) and accepts connections on it, so a Mac can list it under Available and invite it (see Pairing by approval).
The TXT record:

| Key | Value |
|-----|-------|
| `id` | the device's `deviceId` |
| `name` | the device's name |
| `family` | `iphone`, `ipad` or `android` |
| `model` | model identifier, for example `iPhone17,3` |
| `pv` | protocol version, `1` |

A Mac ignores adverts without `id` or with another `pv`. The device stops advertising once it is paired. Both apps
list `_mirrorhowl-dev._tcp` in `NSBonjourServices`.

Everything is plain TCP on the local network. Nothing goes through the internet.

## Connections

The device opens up to three TCP connections to the Mac:

| Opened by               | Role        | Carries                                  |
|-------------------------|-------------|------------------------------------------|
| The device app          | `app`       | pairing, device info, camera (channel 2), files (channel 3) |
| The broadcast extension | `broadcast` | device info, screen (channel 1)          |
| The share extension     | `share`     | files (channel 3), only while it sends   |

They are separate because each extension is its own process. A `share` connection never replaces the app's
connection, gets no UDP offer and does not count as the device being connected. The Mac groups connections by `deviceId`.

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
| `0x05` | pairApprovalRequest | device to Mac | JSON `PairApprovalRequest`: pair by approval |
| `0x06` | pairChallenge | the asked side to the asking side | JSON `PairChallenge`: its nonce |
| `0x07` | pairInvite    | Mac to device (on the device's advert) | JSON `PairInvite`: the Mac asks to pair |
| `0x08` | pairDecision  | device to Mac (on the invite connection) | JSON `PairDecision`: allowed or not |
| `0x10` | videoConfig   | device to Mac | binary, see below           |
| `0x11` | videoFrame    | device to Mac | binary, see below           |
| `0x12` | audioFrame    | device to Mac (screen channel) | binary: the device's sound, see Device sound |
| `0x13` | audioCommand  | Mac to device (broadcast connection) | JSON `AudioCommand`: start or stop sending sound |
| `0x14` | audioStatus   | device to Mac | JSON `AudioStatus`: sound on or off, and why not |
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
| `0x4B` | extensionStatus | Broadcast extension to Mac | JSON `ExtensionStatus` `{"paused"}` when ReplayKit pauses or resumes (device locked), `{"memoryMB", "peakMB", "soundIn", "soundOut", "soundAgeMs"}` every 5 s (sound runs ReplayKit handed over and sent since the broadcast started, and the oldest run's age when it was handed over) |
| `0x4C` | openBroadcastPicker | Mac to device app | none: open the broadcast picker (the app is in front) |
| `0x4D` | appState      | device app to Mac | JSON `AppState` `{"inFront": true, "sharing": false, "volume": 0.9375}` (`sharing` and `volume` optional; `volume`, iPhone and iPad, the system volume while the app is in front, also sent when it changes) |
| `0x4E` | confirmBroadcastSheet | device app to Mac | none: the user tapped Start Sharing in the app; tap the sheet's Start Sharing |
| `0x4F` | broadcastSheetShown | device app to Mac | JSON `SheetFrame` `{"x", "y", "width", "height"}`: the sharing sheet is up; the area it is in, in screen points |
| `0x50` | fileBegin     | both        | JSON `FileBegin`            |
| `0x51` | fileChunk     | both        | u32 transfer id, then bytes |
| `0x52` | fileEnd       | both        | JSON `FileEnd`              |
| `0x53` | fileAck       | both        | JSON `FileAck` (receiver to sender) |
| `0x54` | fileCancel    | both        | JSON `FileEnd`: the sender gave up |
| `0x55` | peerList      | Mac to device app or share extension | JSON `PeerList`: the other devices connected now (docs/file-sharing.md) |
| `0x56` | peerCredentials | Mac to device app | JSON `PeerCredentials`: a secret per other paired device, for direct links |
| `0x57` | peerHello     | device to device (direct link) | JSON `PeerHello` |
| `0x58` | peerHelloReply | device to device (direct link) | JSON `PeerHelloReply`: nonce and proof |
| `0x59` | peerAuth      | device to device (direct link) | JSON `PeerAuth`: proof |
| `0x5A` | sealed        | device to device (direct link) | one whole frame, AES-256-GCM |
| `0x5B` | shareItem     | both, and device to device | JSON `ShareItem`: a link or some text, answered with `fileAck` (docs/file-sharing.md) |
| `0x5C` | fileWait      | Mac to device app or share extension | JSON `FileWait` `{"transferId", "waiting", "message"}`: the Mac holds this file, link or text for an away device, or the device is back and the file goes on (docs/file-sharing.md, Waiting for a device) |
| `0x5D` | itemWaiting   | Mac to broadcast extension | JSON `ItemWaiting` `{"fromName", "kind", "name"}`: the Mac holds something for this device while its app is closed; the extension shows a notification |

Before a connection is trusted (`hello` or pairing accepted), an unknown type or channel closes it. After that, both
sides skip frames of types or channels they do not know (the Mac logs each new type once), so a newer app can add
messages, for example Android's `0x60` to `0x67` (see docs/android.md). A device should still send optional messages
only when the Mac lists their feature in `authResult` (below).

## Pairing

1. On the Mac, the user clicks **Pair New Device**. The Mac shows a random 6-digit code. The code works once,
   expires after 5 minutes, and stops working after 5 wrong tries.
2. On the device, the user picks the Mac and types the code. The device app connects and sends `pairRequest`:

   ```json
   {"protocolVersion": 1, "deviceId": "6F1C...", "deviceName": "iPad", "code": "042917"}
   ```

3. The Mac answers `pairResult`:

   ```json
   {"ok": true, "token": "64 hex characters", "macName": "Studio Mac", "features": ["androidControl"]}
   ```

   or `{"ok": false, "error": "Wrong code. ..."}` and closes the connection.
4. The device keeps the token in its App Group, so the broadcast extension can use it. The Mac keeps the list of
   paired devices (id, name, token). After a successful pairing, the same connection is trusted and stays open.

`deviceId` is a random UUID the device makes once and keeps in the App Group.

The typed code is the fallback (Use a Code Instead on the Mac, Enter a Code Instead on the device). Pairing by
approval, below, is the default.

## Pairing link (QR code)

Pair New Device on the Mac shows a QR code next to the 6-digit code. It holds a link:

```
mirrorhowl://pair?v=1&name=<Mac name>&id=<Mac id>&code=<one-time code>&hosts=<IP,IP>&port=<port>
```

| Key | Value |
|-----|-------|
| `v` | link version, `1`; readers ignore other versions |
| `name` | the Mac's name, which is also its `_devmirror._tcp` service name |
| `id` | a random id the Mac makes once; its `_devmirror._tcp` advert carries it as `id` in the TXT record |
| `code` | the same one-time code the Mac shows (one use, 5 minutes, 5 wrong tries) |
| `hosts` | the Mac's IPv4 addresses, comma-separated (may be empty) |
| `port` | the TCP port of the Mac's listener (may be empty) |

Values are percent-encoded (`%20` for a space, `%2B` for `+`, `%26` for `&`). The device app registers the `mirrorhowl`
URL scheme, so the Camera app's banner opens it; the app's own Scan QR Code reads the same link. After the user confirms
"Pair with (name)?", the device sends the usual `pairRequest` with `code`, trying the Mac found over Bonjour whose `id`
matches (else the service named `name`), then `hosts` with `port`. New Code on the Mac makes a new code and a new QR
code; a code that expires while the window is open is replaced by itself.

## Pairing by approval

Like Bluetooth's numeric comparison: either side starts, both screens show the same 6-digit number made from a random
nonce of each side, and the user allows it on the side that was asked. Allow issues the token exactly as the typed
code does.

**The number.** Each side makes a nonce of 16 random bytes and sends it as base64. The number is SHA-256 over the
ASCII bytes `mirrorhowl-pair-v1`, then the device's 16 nonce bytes, then the Mac's 16 nonce bytes; the first 4 bytes
of the digest as a big-endian unsigned integer, modulo 1,000,000, written as 6 digits with leading zeros. Screens show
it as two groups of three ("482 913"). Test vector: device nonce 16 bytes of `0x01` and Mac nonce 16 bytes of `0x02`
give `040554`.

**The device asks** (the user taps the Mac in the device app). On a connection to the Mac's `_devmirror._tcp`:

1. Device to Mac, `pairApprovalRequest` (instead of `pairRequest`):

   ```json
   {"protocolVersion": 1, "deviceId": "6F1C...", "deviceName": "iPad", "deviceFamily": "ipad", "model": "iPad16,3",
    "nonce": "base64 of 16 bytes"}
   ```

2. Mac to device, `pairChallenge` `{"nonce": "base64 of 16 bytes"}`. Both now show the number. The device says "Make
   sure (Mac) shows 482 913, then click Allow on the Mac"; the Mac shows "Pair iPad? Make sure both show 482 913" with
   Allow and Don't Allow.
3. Mac to device, `pairResult`: `{"ok": true, "token": "...", "macName": "..."}` after Allow, as for a typed code (the
   connection is then trusted and stays open as the app's), or `{"ok": false, "error": "... did not allow pairing."}`
   and close.

The Mac answers `pairResult` with `ok: false` at once when another request is waiting for its user, after 5 requests
in 5 minutes (like the 5 wrong codes), and for another protocol version or a bad nonce. The prompt gives up after 60
seconds (`ok: false`). The Mac keeps pinging the waiting connection and the device answers, as on any connection.

**The Mac asks** (the user clicks Pair next to a device under Available). The Mac connects to the device's
`_mirrorhowl-dev._tcp` advert:

1. Mac to device, `pairInvite`:

   ```json
   {"protocolVersion": 1, "macName": "Studio Mac", "serviceName": "Studio Mac", "nonce": "base64 of 16 bytes"}
   ```

   `serviceName` is the Mac's `_devmirror._tcp` service name, where the device connects after pairing.
2. Device to Mac, `pairChallenge` `{"nonce": "..."}`. Both show the number; the device shows "Pair with Studio Mac?
   Make sure both show 482 913." with Allow and Don't Allow. A device that is paired, pairing or already showing a
   prompt answers `pairDecision` `{"allow": false}` at once and closes.
3. Device to Mac, `pairDecision`:

   ```json
   {"allow": true, "deviceId": "6F1C...", "deviceName": "iPad", "deviceFamily": "ipad", "model": "iPad16,3"}
   ```

   or `{"allow": false}` and close.
4. After `allow`, Mac to device, `pairResult` `{"ok": true, "token": "...", "macName": "..."}`, then the Mac closes.
   The device keeps the token, stops advertising and connects to `serviceName` with a `hello` as usual.

The Mac's Cancel sends `goodbye` on the invite connection and closes it; the device then drops its prompt. Either
side gives up after 60 seconds. The invite connection carries only these frames (no pings).

Optional keys may be missing: `deviceFamily` and `model` in the request, everything but `allow` in the decision. JSON
is sent with sorted keys; readers must not depend on the order. The number only shows that the user approves the
device they meant: the connection is plain TCP on the local network, like the rest of the protocol.

## Hello

Every later connection starts with `hello`:

```json
{"protocolVersion": 1, "deviceId": "6F1C...", "deviceName": "iPad", "token": "...", "role": "broadcast"}
```

`role` is `app`, `broadcast` or `share`. A device app may add `"features": ["peers", "items", "hold"]`: `peers`, it reads
`peerList` and `peerCredentials`; `items`, it reads `shareItem`; `hold`, it reads `fileWait` and `away` in `peerList`
(the app and the share extension; docs/file-sharing.md). A broadcast extension may list `itemWaiting`: it reads
`itemWaiting`. The Mac sends those only to connections that list them.

The Mac answers `authResult` `{"ok": true, "macName": "...", "connection": "direct", "features": ["androidControl"]}`
(`connection` is the Mac's Connection setting, `direct` or `router`; `features` lists what the Mac supports beyond this
document: `"androidControl"` means it handles Android's control messages `0x60` to `0x67`, docs/android.md;
`"fileRelay"` that it passes files on to other devices and sends `peerList` and `peerCredentials`; `"items"` that it
takes and relays `shareItem`, docs/file-sharing.md; `"hold"` that it holds what is sent to an away device and sends
`fileWait`. Missing means none). If the token or the protocol version is wrong it answers
`{"ok": false, "error": "..."}` and closes. Before a connection is trusted, the Mac ignores everything except
`hello`, `pairRequest` and `pairApprovalRequest`.

## Device info

Sent by the app after it connects, and by the broadcast extension whenever the orientation or the frame size changes.

```json
{
  "deviceId": "6F1C...", "name": "iPad", "model": "iPad16,3", "systemName": "iPadOS", "systemVersion": "26.1",
  "screenWidthPoints": 1032, "screenHeightPoints": 1376,
  "screenWidthPixels": 2064, "screenHeightPixels": 2752,
  "scale": 2, "orientation": 1,
  "appBundleId": "com.yourname.MirrorHowl", "deviceFamily": "ipad", "displayCornerRadius": 18
}
```

- Sizes are for the screen held upright (portrait).
- `orientation` uses the `CGImagePropertyOrientation` numbers that ReplayKit attaches to each frame:
  `1` upright, `3` upside down, `6` turn 90° clockwise to look upright, `8` turn 90° counter-clockwise.
- `appBundleId` lets the Mac bring the device app to the front (CoreDevice app service). Older apps also send
  `wifiAddress`; the Mac ignores it.
- `displayCornerRadius` is the screen's real corner radius in points, so the Mac window has the exact shape.
- `deviceFamily` is `iphone`, `ipad` or `android`. Older apps leave it out; the Mac then uses the model (`iPhone...` is an iPhone).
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
- `flags` bit 0 is set for keyframes (IDR). Bit 1 marks a refresh: when the screen stops changing, the device sends
  its last picture once more as a sharp keyframe 250 ms later (and right away after `requestKeyframe`); the Mac leaves
  it out of latency figures.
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

## Device sound

The Mac plays the device's sound live while the screen is shared (on by default, muted per device from the window),
and a recording can include it; both use one stream. It is optional on both sides and never sent unless the Mac asks:

- A broadcast connection that can send sound lists `"deviceAudio"` in `hello.features`. The Mac sends `audioCommand`
  only to such a connection (an older Android app closes the connection on a type it does not know).
- `audioCommand` `{"on": true}` on the screen channel asks for sound; `{"on": false}` stops it. The device answers
  `audioStatus` `{"on": true}`, or `{"on": false, "error": "...", "reason": "permission"}` with the reason in plain
  words and, when it is the Android microphone permission, the code `permission` (the Mac then shows "Allow sound in
  Mirror Howl on the phone" and asks again every 3 s). The Mac asks while sharing is on and sound is on for the device
  or a recording wants it, and sends `{"on": false}` when neither does (muting saves the device's battery and Wi-Fi).
- A new connection starts with sound off: the device turns it off when its connection becomes ready (`authResult`),
  so the Mac asks after it has sent `authResult`, again after every reconnect or path switch.
- While on, the device sends `audioFrame` on the screen channel, over TCP (never UDP), dropped like video when more
  than 3 MB wait:

| Field       | Size    | Meaning |
|-------------|---------|---------|
| pts         | 8 bytes | time of the first sample, µs, the device's monotonic clock (the same clock as `videoFrame`) |
| sampleRate  | 4 bytes | samples per second, 8000 to 192000 |
| channels    | 1 byte  | 1 to 8 (the Mac uses the first two) |
| format      | 1 byte  | `0`: signed 16-bit little-endian, interleaved |
| samples     | rest    | PCM |

iPhone and iPad send the apps' sound that ReplayKit hands the broadcast extension (`audioApp`, usually 44.1 or 48 kHz;
never the microphone). Android 10 and later capture it with `AudioPlaybackCaptureConfiguration` on the sharing
`MediaProjection` (48 kHz stereo, 20 ms runs): only apps that allow capture are heard, and Android needs the
microphone permission for it. Uncompressed PCM is about 1.5 Mbit/s for 48 kHz stereo; the Mac encodes it to AAC
when it writes the file. Older Macs never send `audioCommand`, so newer devices never send sound to them.

Keeping the device silent (iPhone and iPad, off unless the person turns it on): the Mac saves the `volume` the app reported (it reads it while in
front; the broadcast extension's own reading stays at its first value), brings the device to 0 with fast touch
volume-down presses (its level in 1/16 steps, plus one), and presses volume up as many steps as its level when it
stops playing the sound (sharing stops, sound off, disconnect, quit). A report above 0 while held silent is the
person's own change and is left alone.

Live playback on the Mac: the runs are resampled to 48 kHz stereo and go into a small jitter buffer that plays on
the Mac's current default output (AVAudioEngine; the Mac's devices and volume are never changed, the per-device
volume is a gain). It starts once its target is buffered; the target is the longest recent wait between runs plus one
output buffer (40 to 160 ms), raised a little after each underrun. More than the target plus 40 ms waiting drops the
oldest sound (drop rather than drift). A change of sample rate starts a new converter; a reconnect empties the buffer.
The engine stops after 3 s without sound and is built again when the default output changes.

## Screen sharing control

The Mac sends `stopBroadcast` `{"reason": "Sharing was stopped from the Mac."}` on the broadcast connection. The
extension ends the broadcast with that message.

Starting a broadcast needs the system sheet. The Mac brings the device app to the front, then sends `openBroadcastPicker`
on the app connection; the app opens its broadcast picker as a tap on its button would (Mirror Howl is preselected),
and the Mac taps the sheet's Start Sharing (see docs/mcp-tools.md, start_screen_share). The app sends `appState`
`{"inFront": true}` when it connects and whenever it comes to the front or goes to the background (a system sheet or
alert over it still counts as in front), so the Mac knows whether to go back to another app afterwards. Newer apps add
`"sharing": true` while their broadcast runs: after the Mac app restarts, the broadcast reconnects by itself, so the
Mac waits for it (up to 15 s) instead of opening the sheet, which would then offer Stop Sharing. Older apps leave it
out.

With "Start sharing when a device first connects" on, the Mac starts sharing by itself once per Mac app session, the
first time the device's app connects (as soon as fast touch is ready and the device is unlocked). After that only a
request starts it: Start Sharing on the device or the Mac, or `start_screen_share`. A broadcast that ends with a
`goodbye` while the device is unlocked and not paused (Stop Sharing in the app, Control Center) or a `stopBroadcast`
from the Mac counts as stopped by the person: the Mac remembers it for that device (across reconnects and restarts of
either app) and does not start sharing by itself until sharing is started again. A broadcast that drops without a
`goodbye` reconnects by itself; the Mac doesn't start a new one. No messages change for this.

On the device, the app's Start Sharing button opens the same sheet (iOS always asks there) and sends
`confirmBroadcastSheet` on the app connection. When fast touch is ready, the Mac then reads the screen and taps the sheet's
Start Sharing for the user, as above but without opening the picker again; otherwise the user taps it.

Whenever the app opens the sheet (either way), it sends `broadcastSheetShown` as soon as the sheet is up: the sheet
belongs to the system, so the app sees it as becoming inactive (checked every 10 ms) and sends the whole screen as the
frame (as the screen is held) at once. Measured on an iPhone 16 with iOS 27, the sheet takes a tap 7 to 14 ms after the
Mac hears of it; `willResignActiveNotification` comes too early (taps up to 300 ms after it were ignored). The first time on a device model and orientation, the Mac finds Start Sharing by reading the
screen and remembers where it is as a fraction of the sheet's frame; later it taps that spot as soon as the frame
arrives. It then reads the screen every 100 ms for 1.5 s and taps again only while the sheet still shows Start Sharing:
the button turns into Stop Sharing at once, and a second tap there would cancel. If no picture follows within 5 s (iOS
counts down about 3 s after Start), it falls back to reading the screen. Reading the screen before the broadcast runs
needs a CoreDevice screenshot (about 0.3 s on an iPhone) and text recognition, so each check takes longer than 100 ms. The broadcast extension writes whether it is sharing
to the App Group (`broadcasting`) and posts the Darwin notification `<app group>.broadcastChanged`; the app's button
reads it and says Stop Sharing while it is on. Stop Sharing posts `<app group>.stopBroadcast`, and the extension ends
the broadcast. A stop someone asked for (Stop Sharing in the app, or `stopBroadcast` from the Mac) ends it with no
error (`finishBroadcastWithError` is called with nil through its Objective-C entry point), so iOS shows no "Live
Broadcast ... has stopped" alert. Only a broadcast that ends because of a problem (the Mac refused it or stayed away
for 30 s) ends with an error, and iOS shows that alert with the reason. Older device apps always raise it; the Mac
then closes it (OK) right after its own stop.

## Camera

The camera is off until asked. The Mac sends `cameraCommand` on the app connection:

```json
{"on": true, "position": "front"}
```

The app answers `cameraStatus` `{"on": true, "position": "front"}`, or with `"error"` (for example when camera access
is off). It also sends `cameraStatus` when the camera changes on the device. Camera video is never mirrored on the
wire; the Mac mirrors only its own preview of the front camera.

## Files

Files go both ways on channel 3 of the app connection (device to Mac also on a `share` connection: Share, Mirror Howl
in Photos, Files or any app sends the items without the app being open), up to 2 GB each, in 256 KB chunks:

1. `fileBegin` `{"transferId": 7, "name": "photo.png", "size": 700000, "contentType": "public.png"}`
2. `fileChunk` frames: u32 transfer id, then the bytes, in order.
3. `fileEnd` `{"transferId": 7}`.
4. The receiver answers `fileAck` `{"transferId": 7, "ok": true, "savedName": "photo.png"}` or `{"ok": false, "error": "..."}`.

The sender waits until the network takes each chunk before reading the next, so memory use stays flat. If it gives
up, it sends `fileCancel`. The receiver writes to a hidden partial file and renames it only when every byte arrived;
names are cleaned (no folders, no hidden files) and never overwrite an existing file ("photo 2.png").
The Mac saves into `~/Downloads/Mirror Howl`; the device saves into Documents/Received (visible in Files).

`fileBegin` may also carry `to` (device to Mac: pass the file on to that device instead of saving it), and `from` and
`fromName` (the device the file comes from, when that is not the other end of the connection). See
docs/file-sharing.md for sending from one device to another, through the Mac or directly.

## Keep-alive and clocks

The Mac sends `ping` every 2 seconds (the first after 0.5 s) and closes a connection that has sent nothing for 20
seconds. The device answers with `pong`, adding its own clock.

The device watches the other way (iPhone, iPad, the broadcast extension and Android): once a connection is trusted,
it is dead when nothing at all has arrived from the Mac for 7 seconds (about three missed pings), and the device
closes it and connects again. This covers a Mac app that quit or relaunched without its `goodbye` reaching the device,
or a link that went away; TCP alone can take minutes to notice. Time the device spent suspended or asleep does not
count. When the Mac's `_devmirror._tcp` service appears again on the network (often because the Mac app just
started), a connected device sends its own `ping` at once and closes the connection if no byte comes back within
2.5 seconds; a device that is not connected connects at once instead of waiting for its next try. The Mac answers a
device's `ping` with `pong`, as it always has, so this needs no new message and works with every Mac version.

The broadcast extension does not end the broadcast when its connection drops: it connects again every 2 seconds for
30 seconds (the Mac app relaunching), and ends it only after that, or at once when the Mac refused it (wrong token or
version) or asked it to stop.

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

`protocolVersion` is in `hello`, `pairRequest`, `pairApprovalRequest`, `pairInvite` and the device advert (`pv`). The Mac refuses versions it does not speak, with a message that
says to update both apps. New message types get new numbers; existing layouts do not change within a version.
