# File sharing between devices

Files go between the Mac and every paired iPhone, iPad and Android device (docs/protocol.md, Files), and from one
device to another:

- **Through the Mac** while the Mac app runs: the Mac passes the file on over the other device's own connection.
- **Directly** when the Mac is off or out of reach: the two devices connect to each other on the local network, using
  a secret the Mac gave them earlier.

The code is in `MirrorHowlKit/Sources/MirrorHowlKit/PeerSharing.swift` (messages, credentials, handshake, encryption,
rate limit, relay table, the "Send to" list), `Apps/MirrorHowlMac/FileRelay.swift` (the Mac's relay),
`Apps/MirrorHowlShared/PeerLink.swift` (iOS links) and `Android/.../net/PeerNet.kt` with `protocol/PeerLink.kt`
(Android). Tests: `PeerSharingTests.swift` and `PeerLinkTest.kt`, with the same crypto vectors on both sides.

## What people see

Share, Mirror Howl in any app (iOS share extension, Android share sheet), or Files and Photos in the app, opens **Send
to** when there is somewhere else to send than the Mac:

- The Mac, selected by default, then the other devices connected to the Mac now, then the paired devices whose app is
  not connected, with "Open Mirror Howl on iPhone to receive" (the Mac holds what goes to them; see Waiting for a
  device).
- With the Mac not connected: the Mac greyed out, each paired device found on the network as "realme (direct)", and
  the others greyed out with what to do ("Open Mirror Howl on iPad to receive").
- With only the Mac to send to, nothing changes: the file goes to the Mac at once, as before.

The choice is made fresh for every share (`SendChoice` in `PeerSharing.swift`, `SendChoice` in `PeerLink.kt`):

- It starts on the Mac (when the Mac is not connected, on the first device found directly), never on the device used
  last; in the apps' own Send to, the Mac is checked again after each send.
- The list updates while it is open (the Mac connects, devices come and go). That never moves a row the person
  picked; if the picked device goes away, the first choice (the Mac) is checked again.
- Nothing is sent until Send is tapped. The button names the device ("Send to realme") and sends only to the row that
  was checked when it was drawn, once; if the checked row changed in between, the tap does nothing.
- Cancel, or swiping the share sheet away, stops the share: nothing more is sent from it.

The sender sees the progress and the result, with the device it went to: "Sent photo.png to realme" (the share sheet
shows "Sent to realme"), or why not ("realme went away before photo.png arrived."). The receiver saves the file where
files from the Mac go, with the same progress, and says who it is from ("Received photo.png from iPad"):

| Device | Where files land |
|--------|------------------|
| Mac | `~/Downloads/Mirror Howl` (Received list in the app, Show in Finder) |
| iPhone, iPad | Files app: On My iPhone/iPad, Mirror Howl, Received (and the app's Files list) |
| Android | Downloads, Mirror Howl (the app's Received list) |

## Through the Mac

1. A device app says it reads the new messages with `"features": ["peers"]` in its `hello` (older Android apps close
   the connection on message types they do not know, so the Mac sends them only to apps that ask). The Mac lists
   `"fileRelay"` in `authResult.features`.
2. The Mac sends `peerList` (`0x55`) to each such app and share-extension connection right after `authResult`, and
   again whenever a device app connects, leaves or is renamed:

   ```json
   {"peers": [{"id": "6F1C...", "name": "realme", "family": "android"}]}
   ```

   It lists the devices whose app connection is up, without the receiver itself.
3. The sender sends the file to the Mac as usual (docs/protocol.md, Files) with `to` in `fileBegin`:

   ```json
   {"transferId": 7, "name": "photo.png", "size": 700000, "to": "6F1C..."}
   ```

4. The Mac does not save it. It sends `fileBegin` to the target on the target's app connection with a transfer id of
   its own (from `0x80000000` up, so it never clashes with the Mac's own sends) and `from`/`fromName` (the sender's id
   and name), then each `fileChunk`, `fileEnd` or `fileCancel` as it arrives. The target's `fileAck` goes back to the
   sender under the sender's transfer id. Nothing touches the Mac's disk, so relayed files are not in its Received
   list.
5. Memory stays flat: when more than 8 MB wait to go out to the target, the Mac stops reading the sender's connection
   until less than 2 MB wait. The sender already waits for the network before reading the next chunk.
6. If the target's connection ends mid-transfer, the sender gets `fileAck` `{"ok": false, "error": "realme went away
   before photo.png arrived."}` and stops sending at once. If the sender's connection ends, the Mac sends `fileCancel`
   to the target, which deletes the partial file. A target that is not connected when the file starts is away: see
   below.

The Mac links are plain TCP on the local network, authenticated with the pairing token, as in docs/protocol.md.

### Waiting for a device

iOS suspends Mirror Howl soon after it leaves the front, and there is no server and no push, so an iPhone or iPad
cannot take anything while its app is suspended. The Mac holds what is sent to it instead (`RelayHolds` in
`HeldItems.swift`, `FileRelay.swift`):

1. A sender that lists `"hold"` in its `hello` (the iOS app and share extension, the Android app) also gets, in
   `peerList`, the paired devices whose app is not connected, with `"away": true`. Send to lists them last, with
   "Open Mirror Howl on iPhone to receive".
2. A file, link or text for an away device: the Mac answers `fileWait` (`0x5C`) `{"transferId": 7, "waiting": true,
   "message": "Waiting for iPhone: open Mirror Howl on iPhone to receive."}`.
   - A link or text: the Mac keeps it in memory; the sender is done ("iPhone gets it when Mirror Howl opens there
     (within 10 minutes).").
   - A file: the sender stops before its next chunk and waits, showing the message. The Mac keeps only the chunks that
     were already on their way (at most 16 MB for one file, 64 MB in all; beyond that it stops reading the sender).
     Nothing is written to the Mac's disk.
3. When the device's app connects (after `authResult`), the Mac delivers everything held for it, oldest first: links
   and texts from memory; a file only if its sender is still connected: the Mac sends the device `fileBegin` and the
   kept chunks, then `fileWait` `{"waiting": false}` to the sender, which sends the rest as usual.
4. Never longer than 10 minutes. Then, or when the Mac holds 64 things already, the sender (if still connected) gets
   `fileAck` `{"ok": false, "error": "iPhone isn't open. Ask them to open Mirror Howl, then send again."}`. A file is
   dropped when its sender's connection ends; a forgotten device's items are dropped at once.
5. A link or text passed on to a device that leaves before it answers (its app was suspended) is held again.

Senders without `"hold"` (older apps) get no away devices and an immediate "isn't open" answer, as before.

### Notifications on iPhone and iPad

Android shows a notification for links and text while its app is in the background (its service keeps running). iPhone
and iPad show one only where iOS lets Mirror Howl run, with no server:

| The iPhone or iPad | What happens |
|--------------------|--------------|
| App in front | No notification: the item is listed in Files, Received (a web link opens) |
| App left a moment ago (iOS gives it about 30 s), or a file is still arriving | Received at once, and a notification: "realme sent you a photo" with its name. Links: **Open**, files: **Open**, text: **Copy**. A tap opens the app on that item in Received |
| App suspended while the screen is shared | The Mac holds the item; the broadcast extension, still running, shows "realme sent you a photo. Open Mirror Howl to receive it." A tap opens the app, and the item arrives as soon as it connects |
| App suspended and not sharing | No notification is possible. The Mac holds the item for 10 minutes and delivers it when Mirror Howl is opened |

Just before iOS suspends the app, it closes its connection to the Mac on purpose, so the Mac knows at once that it is
away (an iPad sending its camera keeps it). The broadcast extension lists `"itemWaiting"` in its `hello`, and the Mac
sends it `itemWaiting` (`0x5D`) `{"fromName": "realme", "kind": "photo", "name": "photo.png"}` for each item it starts
to hold (`kind`: `file`, `photo`, `link` or `text`). The app asks for permission the first time it is back in front after
something could not be shown, or from Allow Notifications in Files; nothing waits on the answer, and with notifications
off everything still arrives the same way.

## Directly

### Trust

The Mac keeps a random 32-byte master key (in its settings, next to the paired devices). For each pair of paired
devices A and B it derives their secret:

```
secret = HKDF-SHA256(ikm: master key,
                     salt: SHA-256(token of the device with the smaller id) || SHA-256(token of the other),
                     info: "mirrorhowl-peer-v1|<smaller id>|<larger id>", 32 bytes)
```

Only the Mac can make it, it is the same for A and B, and pairing either device again (a new token) changes it. The
Mac sends each app connection that asked (`peers`) `peerCredentials` (`0x56`) after `authResult` and whenever paired
devices change:

```json
{"peers": [{"id": "6F1C...", "name": "realme", "family": "android", "secret": "base64 of 32 bytes"}]}
```

It is the whole list each time: the device replaces what it had. iOS keeps it in the App Group (for the share
extension), Android in the app's private settings, like the pairing token.

### Revocation

Forget on the Mac removes the device from the paired list, so every other device connected then gets a list without
it at once, and any other device gets it the next time it connects to the Mac. The forgotten device itself drops all
its secrets when the Mac refuses its token (or when Forget Mac is used on the device). Pairing a device again issues
new secrets for all of its pairs.

The limit: a device that stays away from the Mac keeps its old list. Until it next connects to the Mac, it can still
make direct links with the forgotten device, if that device also kept its secrets (it was offline when the Mac forgot
it and has not connected to the Mac since).

### Finding each other

A device that can take files advertises `_mirrorhowl-peer._tcp` (service name: the device's name) with TXT `id` (its
device id), `family` and `pv` (`1`). A sender browses for it and connects to the advert whose `id` matches.

- iPhone and iPad advertise and browse with Network.framework with peer-to-peer allowed, so two Apple devices also find
  each other over peer-to-peer Wi-Fi (AWDL) without a router. They advertise only while Mirror Howl is open and in
  front: iOS gives apps no background listening. "Send to" then says "Open Mirror Howl on iPad to receive".
- Android advertises while its app's service runs (it already runs to keep the Mac connection, while the phone is
  paired), and browses only while the app is open. Android pairs with other devices over the same Wi-Fi network only.
- Nothing advertises without at least one secret, so a device that never met another one through the Mac stays quiet.
- The listener uses port 48302 when it is free (any port otherwise), so an address a device found earlier stays right
  after the other app restarts. Android looks the device up again just before it connects, and if Android's mDNS cache
  still gives an old port and the connection is refused, it tries port 48302 on the same address.

### Handshake

On a TCP connection from the sender (initiator I) to the receiver (responder R):

1. I to R, `peerHello` (`0x57`): `{"protocolVersion": 1, "deviceId": "<I>", "deviceName": "iPad", "nonce": "<16 bytes, base64>"}`.
2. R looks up the secret for I. None: `peerHelloReply` (`0x58`) `{"ok": false, "error": "..."}` and close. Otherwise
   `{"ok": true, "deviceId": "<R>", "deviceName": "realme", "nonce": "<R's 16 bytes>", "proof": "<base64>"}` with
   `proof = HMAC-SHA256(secret, "mirrorhowl-peer-reply-v1|<I>|<R>|" || nonce I || nonce R)`.
3. I checks that R is the device it meant and the proof, then sends `peerAuth` (`0x59`) `{"proof": "<base64>"}` with
   label `mirrorhowl-peer-auth-v1` instead. R checks it.
4. Both derive one key per direction:
   `HKDF-SHA256(ikm: secret, salt: nonce I || nonce R, info: "mirrorhowl-peer-session-v1|<from id>><to id>", 32 bytes)`.

Every frame after that, both ways, is a `sealed` frame (`0x5A`, channel 0) whose payload is AES-256-GCM of the whole
inner frame (length, type, channel, payload), ciphertext then the 16-byte tag. The 12-byte nonce is 4 zero bytes and a
64-bit big-endian counter, from 0 per direction and one up per frame; it is not sent, so a replayed, dropped or
reordered frame fails to open and the link closes. Inside, files go exactly as to the Mac (`fileBegin` with `from` and
`fromName`, chunks, `fileEnd`, `fileAck`), then `goodbye`. Proofs are compared in constant time.

### Limits on the listener

- Never an unknown device: no secret for the id in `peerHello`, no link.
- The handshake must finish in 5 seconds; a link silent for 60 seconds is closed.
- At most 10 connections a minute from one address; 3 failed handshakes from an address block it for 5 minutes; at
  most 4 links at once.

## Links and text

Links and plain text go the same ways as files, like AirDrop: Share, Mirror Howl in Safari, Chrome or a notes app
(iOS share extension, Android share sheet with `EXTRA_TEXT`), then the same **Send to** list. The code is
`MirrorHowlKit/Sources/MirrorHowlKit/ShareItems.swift` and `ShareItems` in `Android/.../protocol/PeerLink.kt`.

- One `shareItem` frame (`0x5B`, channel 3) carries each one: `{"itemId": 9, "kind": "link", "text":
  "https://example.com/a", "title": "Example"}`. `kind` is `link` when the shared text is a single http or https URL
  and nothing else, `text` otherwise. `to`, `from` and `fromName` work as in `fileBegin`. The receiver answers with
  `fileAck` whose `transferId` is the `itemId` (the same id space as the sender's file transfers).
- A side that understands it lists `"items"` in `hello.features` (device apps) and in `authResult.features` (the Mac).
  The Mac sends and relays `shareItem` only to connections that listed it; otherwise the sender gets `fileAck`
  `{"ok": false, "error": "Update Mirror Howl on realme to receive links and text."}`. Through the Mac, the Mac gives
  the item a relay id as for files and passes the target's `fileAck` back. Directly, it is one more sealed frame on
  the link.
- Limits: the text is at most 100 KB (UTF-8), the title at most 2048 characters, and blank text is refused. The
  sender checks the same limits before sending.
- Only http and https links are ever opened, and only by the receiver's own code: anything else (`javascript:`,
  `file:`, `intent:`, custom schemes) is shown and can be copied, never opened.

What the receiver does:

| Device | Link | Text |
|--------|------|------|
| Mac | Opens in the default browser (the Open Links switch in Received Files turns this off) and is listed | Goes to the clipboard and is listed |
| iPhone, iPad | Opens in the browser while the app is in front, and is listed; a notification while the app is in the background (see Notifications on iPhone and iPad) | Listed; a notification while the app is in the background |
| Android | Listed; a notification while the app is in the background | Listed; a notification while the app is in the background |

Each keeps the newest 100 in a Received list with **Open** (web links) or **Copy** (text, and links that are not web
links), and a button to remove one.

## Limits

- iPhone and iPad take files directly only while Mirror Howl is open on them. Through the Mac they take files whenever
  their app is connected (as for files from the Mac); while it is not, the Mac holds them for 10 minutes.
- A device learns its secrets from the Mac, so two devices can link directly only after each connected to the Mac at
  least once after the other was paired.
- Up to 2 GB per file, as for the Mac.
- The relay needs the sender connected to the Mac (the share extension connects by itself). The receiving app must be
  connected, or opened within 10 minutes; a held file also needs its sender to stay connected until then.

## Testing on real devices

These hooks only send or clean up test data; normal use never triggers them. They exist only in Debug builds: release
builds (the downloads, TestFlight, `scripts/install-ios.sh <UDID>` and `scripts/install-android.sh --release`) do not
have them. Build and install a Debug build with `scripts/install-ios.sh --debug <UDID>` (iPhone, iPad) or
`scripts/install-android.sh` (Android; debug is its default).

- iPhone, iPad: `xcrun devicectl device process launch --device <UDID> --terminate-existing <bundle id> -- -sendTestFile
  <name in the app's Documents> -sendTestTo <device id or mac>` sends that file once the target is in Send to.
  `-cleanTestFiles YES` deletes files named `mh-test-…` or `mh-agent-test-…` (and partial files) and test links and
  texts. Copy a file in with `xcrun devicectl device copy to --domain-type appDataContainer`.
- Android, only while USB or wireless debugging is on: `adb shell am start -S -a android.intent.action.SEND ...
  --es mirrorhowl.sendTo <device id or mac>` sends a shared file (`EXTRA_STREAM`) or text (`EXTRA_TEXT`) without the
  picker, also while the phone is locked; `--ez mirrorhowl.cleanTest true` removes test files and items. The file
  must be readable by the app (one it saved itself, in Downloads, Mirror Howl, works).
