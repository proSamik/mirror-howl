# MCP tools

The Mac app has a built-in MCP server. AI agents (Claude Code, Codex, Cursor, any MCP client) use it to see and
control a connected iPhone or iPad.

- Transport: Streamable HTTP with plain JSON responses (no server-sent events stream).
- Address: `http://127.0.0.1:48300/mcp`. It only listens on this Mac (loopback), not on the network.
- Auth: `Authorization: Bearer <token>`. The token is in the Mac app's Settings (⌘,), Agent. **New Token** makes a new one.
- JSON-RPC 2.0 is handled by hand (no MCP SDK): `initialize` (echoes the client's `protocolVersion`), `ping`,
  `tools/list`, `tools/call`. Notifications get HTTP 202. Batches are answered as arrays. `DELETE /mcp` returns 200.

## Connect an agent

Claude Code, over HTTP (copy the exact line from Settings, Agent; it has your token):

```sh
claude mcp add --transport http mirror-howl http://127.0.0.1:48300/mcp --header "Authorization: Bearer <token>"
```

Clients that only speak stdio can use the zero-dependency proxy in `mcp/mirror-howl-mcp.mjs` (Node 18+):

```sh
claude mcp add mirror-howl -e MIRROR_HOWL_TOKEN=<token> -- node /path/to/mirror-howl/mcp/mirror-howl-mcp.mjs
```

Set `MIRROR_HOWL_URL` if you changed the port.

## Several devices

Every tool except `list_devices`, `list_received_files` and `wait` takes an optional `device_id`. `get_device_info`
also reports `streamCodec` and the received stream size (`screenWidthPixels` x `screenHeightPixels`). It can be left out
when one device is connected. With several, a call without it fails with a message that lists every device's name,
family and id. `list_devices` and `get_device_info` include `family` (`iphone` or `ipad`) and `is_locked`.

## Coordinates

All positions are device **points** (not pixels), with the origin at the top left of the screen as it is held now.
`get_device_info` gives the size in points. `get_ui_tree` gives each line of text with its frame and centre in points,
ready for `tap`. If you only have a screenshot, convert: `points = pixels * (width in points / screenshot width)`.
`tap_element` needs no coordinates at all.

## Instructions sent to agents

The server's `initialize` result includes these instructions:

- Take a screenshot before every action and after it, and check that the screen changed as expected.
- `get_ui_tree` lists the text on the screen and `tap_element` taps a text by its words. Icons and pictures without text
  are not listed: tap those by position from a screenshot.
- If there is no screen picture, call `start_screen_share`. If the device is locked, ask the user to unlock it; never
  type a passcode.
- **Camera privacy:** call `camera_frame` (and `start_camera`) only when the user asked to look at or use the camera.
- Use `wait` after launching apps or while content loads.
- If a tool says control needs fast touch, tell the user the step it names. The Mac app's Set Up Fast Touch checklist
  shows the same steps. Screenshots and `get_ui_tree` still work.

## Tools

Everything goes through iOS 27's CoreDevice developer services over the tunnel macOS keeps to paired devices (see
[coredevice-hid.md](coredevice-hid.md)); nothing extra runs on the device.

| Tool | Arguments | Returns | Done with |
|------|-----------|---------|-----------|
| `list_devices` | none | JSON list: id, name, family, model, screen size, orientation, live streams, lock state, whether control is ready | the Mac's state |
| `get_device_info` | `device_id` | JSON for one device, with `sound`: `on`, `live` (sound arrives and plays now), `volume` (0 to 1, on the Mac), `state` in words, `latencyMs` (device to Mac speaker) while live | the Mac's state |
| `screenshot` | `max_width` (default 1024) | PNG of the screen, plus a line saying where it came from | the live stream, else the screen capture service |
| `camera_frame` | `max_width` (default 1024) | JPEG of the latest camera frame. Only when the user asked for the camera | the device app |
| `get_ui_tree` | `max_elements` (default 400) | The text on the screen, line by line: text, frame, centre | text recognition (Vision) on the newest picture |
| `tap` | `x`, `y` | Text | fast touch |
| `tap_element` | `label`, optional `index` | Taps the text with those words; nothing matching: the screenshot and a note to tap by position | text recognition, then fast touch |
| `double_tap` | `x`, `y` | Text | fast touch |
| `long_press` | `x`, `y`, `duration_ms` (default 1000) | Text | fast touch |
| `swipe` | `from_x`, `from_y`, `to_x`, `to_y`, `duration_ms` (default 300) | Text | fast touch |
| `type_text` | `text` (`\n` is Return) | Text; US keyboard characters only | fast touch keyboard (HID keys) |
| `press_button` | `button`: `home`, `volumeUp` or `volumeDown` | Text | fast touch |
| `system_action` | `action`: `home`, `app_switcher`, `control_center`, `notification_center`, `spotlight`, `lock` | Text | fast touch |
| `get_orientation` | none | `portrait`, `landscape_left`, `landscape_right` or `portrait_upside_down` | SpringBoard (Android: the screen's shape) |
| `set_orientation` | `orientation` (one of the above) | Text; says if the device ignored the turn, the app doesn't rotate or Rotation Lock is on | devicecontrol, then SpringBoard to check (Android: the app's `rotate` action) |
| `get_camera_capabilities` | none | JSON: lenses, zoom, Cinematic and blur, Center Stage, focus, exposure, light, resolutions, frame rates, HDR, stabilization, Pro fields, current values. Only when the user asked | the device app |
| `set_camera` | any of: `lens`, `zoom`, `cinematic`, `aperture`, `center_stage`, `focus_x`/`focus_y`, `exposure_bias`, `lock_focus_exposure`, `lock_white_balance`, `torch`, `resolution`, `frame_rate`, `hdr`, `stabilization`, `show_video_effects`, `exposure_mode`, `iso`, `shutter`, `focus_mode`, `lens_position`, `white_balance`, `temperature`, `tint`, `color_space` | The new state; unsupported parts are skipped and named. Only when the user asked | the device app |
| `press_shortcut` | `key`, `modifiers` (`command`, `shift`, `option`, `control`) | A hardware-keyboard shortcut, e.g. v with command to paste | fast touch keyboard |
| `launch_app` | `bundle_id` (Android: the package name) | Text | app service; Android: the accessibility service |
| `list_apps` | none | JSON of the installed apps: name, bundle id, running | app service |
| `start_screen_share` | none | Starts sharing with no touch on the device | app service, the device app, text recognition, fast touch |
| `stop_screen_share` | none | Stops sharing | the broadcast extension |
| `start_camera` | `position`: `front` (default) or `back` | Turns the device camera on | the device app |
| `stop_camera` | none | Turns it off | the device app |
| `get_clipboard` | none | Plain text on the device clipboard | pasteboard service |
| `set_clipboard` | `text` | Puts text on the device clipboard | pasteboard service |
| `send_file_to_ipad` | `path`, or `name` + `content_base64` (up to 20 MB) | Sends a file to the device app (iPhone, iPad: Files, On My iPhone/iPad, Mirror Howl, Received; Android: Download/Mirror Howl and the app's Received list) | the device app (opened with the app service if needed) |
| `list_received_files` | none | Files the devices sent to the Mac, newest first, with the sender (`from`, `deviceId`) when known | the Mac |
| `start_recording` | `mode` (`clean` or `demo`), `sound` (boolean); both default to the Mac app's Recording settings | JSON: `recording`, `mode`, `sound`, `microphone`, the folder or file in `path`, `note` | the Mac |
| `stop_recording` | none | JSON: `path` (the first file), `paths` (all of them when Clean split the recording), `durationSeconds`, `note` | the Mac |
| `set_device_sound` | `on` (boolean), `volume` (0 to 1); at least one | Plays the device's sound live on the Mac while its screen is shared, or mutes it (the device stops sending sound); sets this device's volume on the Mac. Never changes the Mac's audio devices or system volume. Returns the `sound` JSON of `get_device_info` | the Mac and the device's broadcast |
| `wait` | `ms` (max 10000) | Text | the Mac |

Notes:

- Touches, swipes, long presses, buttons, keys and system gestures use **fast touch** (CoreDevice HID, about 30 ms).
  The reply says so, e.g. "(via fast touch (CoreDevice))". When fast touch is not ready, the tool says
  which setup step is missing (see Errors).
- Action tools reply as soon as the input was sent. Take a screenshot afterwards to see the result; animations may need
  a moment.
- System gestures use quick shapes: App Switcher is one swipe up to 60% of the height in 250 ms, a 350 ms hold, then
  lift; Control Center, Notification Center and Spotlight swipes take 200 ms. For tuning on a device:
  `defaults write <Mac bundle id> DMSwitcherStop 0.6` (also DMSwitcherMoveMs, DMSwitcherHoldMs, DMEdgeSwipeMs,
  DMHomeSettleMs). `spotlight` goes to the Home Screen first. `notification_center` is best effort.
- `screenshot` uses the live stream frame (iOS sends frames only when the screen changes, so an older frame is usually
  still right). Only when there is no frame, or it is more than 10 s old, does it ask CoreDevice's screen capture
  service, which takes about 0.3 s on an iPad and 1 to 5 s on an iPhone (a photo wallpaper makes a big PNG). The text
  says "from the live stream" or "from the device's screen capture".
- `get_ui_tree` and `tap_element` read the newest screen picture with Vision's text recognition (no language
  correction, so labels like "Wi-Fi" stay as they are). Matches rank the whole text first, then the words inside a
  longer line (the tap goes to that part of the line), then any part of a word; among equals, top to bottom.
  `index` picks among them. When nothing matches, nothing is tapped and the reply carries the screenshot (MCP image
  content) and a note to tap by position. When Vision's accurate reader breaks in the running app (its compiled model
  went away, for example after the app was replaced on disk), a read goes to a fresh helper process; a helper that
  must first compile the model (20 s to minutes) keeps doing that in the background while Vision's fast reader answers,
  and the next read uses the warm helper. No restart is needed.
- `type_text` sends hardware key presses (the keyboard usage page through the Indigo HID service, Shift held for
  capitals and symbols), read with the device's hardware keyboard layout, so it assumes the US layout. Characters
  outside it (accents, emoji, other scripts) are refused with a message: put the text on the clipboard with
  `set_clipboard`, then `press_shortcut` v with `[command]`. `\n` is Return, `\t` Tab, `\b` Delete.
- `press_shortcut` keys: one character, or `return`, `tab`, `space`, `escape`, `delete`, `forwarddelete`, `up`,
  `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`.
- `set_orientation` turns the device itself through CoreDevice's devicecontrol service (like Xcode's Rotate buttons),
  in the fewest 90 degree steps, then asks SpringBoard whether the screen followed. If it did not, the device is turned
  back and the reply says "This app doesn't rotate" or, with Rotation Lock on, "Turn off Rotation Lock". Each turn's
  answer says how the device is turned now; when it is still the same, the device ignored the turn and the reply says
  "The iPhone ignored the turn from the Mac. Turn it by hand." An iPhone 16 on iOS 27.2.1 does this every time, in
  every app and with Rotation Lock off (Xcode's own `devicectl device orientation set` answers "portrait" on it too),
  while an iPad Pro on the same iPadOS turns.
- On Android, `set_orientation` and `get_orientation` work too: the phone turns its own screen (docs/android.md,
  `rotate`) once Mirror Howl may modify system settings there; without it the reply says how to allow it.
- On Android, `launch_app` takes the package name (`com.android.settings`, `com.android.chrome`) and the phone opens the
  app through its accessibility service, the same path as taps; with that service off it says control is off. Tools
  that need a CoreDevice service Android does not have (`list_apps`, the clipboard) say that they are not
  available on the device.
- `list_apps` lists the installed apps that are not hidden, by name, each with `running` when one of its processes
  runs now.
- `start_screen_share`: notes whether the device app is in front, opens it (app service) and has it open its broadcast
  picker (the system sheet, Mirror Howl chosen). When the app reports the sheet's frame and the Start button's spot on
  this model is known, it taps that spot at once (a second or less). Otherwise it reads the screen with text
  recognition until it finds the
  sheet's Start Sharing (the nearest one under its "Screen Sharing" title, so the app's own button is never taken),
  taps it with fast touch, taps it again if the sheet is still up 3 s later, waits for the picture, closes the leftover
  sharing panel by tapping its dimmed background (Home when the panel ignores that tap, seen on iPhone), and when the app was not in front, goes back with the swipe along the
  bottom edge (iOS's gesture for the previous app; from the Home Screen that is the app used last). A leftover "Live
  Broadcast ... has stopped" alert is accepted with OK, or with Home when it ignores the tap. The whole flow gives up
  after 30 s.
  The same flow runs when the user taps Start Sharing in the device app (it tells the Mac with
  `confirmBroadcastSheet`, see docs/protocol.md): the sheet is already opening, so the Mac only taps its Start Sharing.
  The spot where text recognition found the button is remembered per model and orientation for the fast path.
- Files that users share from the device (Share, Mirror Howl in Photos, Files or any app) arrive through the share
  extension's own connection and are listed by `list_received_files` like the others.
- `send_file_to_ipad` works for iPhone and Android too. `path` must be readable by the Mac app. Files up to 2 GB.
- Locked device: tools that need the screen say "The device is locked. Unlock it with Face ID, Touch ID or the
  passcode; mirroring resumes on its own." The lock state comes from SpringBoard (iOS 27.2 or later). The Mac never
  types a passcode.

## Errors

Problems come back as a normal tool result with `isError: true` and a sentence that says what to do, for example:

- `No device is connected. On the iPhone or iPad, open Mirror Howl and pair with this Mac.`
- `The device is connected but no screen picture has arrived yet. Call start_screen_share ...`
- `Control needs fast touch on iPad: Developer Mode is off. Turn it on in Settings, Privacy & Security, Developer Mode,
  then restart the iPad and tap Enable. Screenshots and get_ui_tree still work.`

Protocol problems (bad JSON, unknown method) use JSON-RPC errors (`-32700`, `-32601`, `-32602`).
A missing or wrong token gets HTTP 401.

### Fast touch not ready

Input tools (`tap`, `tap_element`, `double_tap`, `long_press`, `swipe`, `type_text`, `press_button`, `press_shortcut`,
`system_action`, `launch_app`, the clipboard and rotation) on an iPhone or iPad without fast touch fail with the missing
steps of the Mac app's Set Up Fast Touch checklist, checked live with `devicectl` (paired with this Mac, Developer
Mode, iOS or iPadOS 27 or later, fast touch connected). Read-only tools (`screenshot`, `get_ui_tree`, `get_device_info`,
`list_devices`) keep working. Examples:

- `Control needs fast touch on iPhone: This Mac isn't paired with the iPhone. Connect the iPhone to this Mac with a
  cable once and tap Trust on it. Then turn on Developer Mode in Settings, Privacy & Security, Developer Mode, and
  restart the iPhone. Screenshots and get_ui_tree still work.`
- `Control needs fast touch on iPad: The iPad has iPadOS 26.4; fast touch needs iPadOS 27 or later (Settings, General,
  Software Update). Screenshots and get_ui_tree still work.`
- `Control needs fast touch on iPad: Fast touch isn't connected: Connecting to iPad. Try again in a few seconds, or ask
  the user to click Retry in Settings, Control in the Mac app. Screenshots and get_ui_tree still work.`
