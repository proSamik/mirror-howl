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
claude mcp add --transport http device-mirroring http://127.0.0.1:48300/mcp --header "Authorization: Bearer <token>"
```

Clients that only speak stdio can use the zero-dependency proxy in `mcp/device-mirroring-mcp.mjs` (Node 18+):

```sh
claude mcp add device-mirroring -e DEVICE_MIRRORING_TOKEN=<token> -- node /path/to/device-mirroring/mcp/device-mirroring-mcp.mjs
```

Set `DEVICE_MIRRORING_URL` if you changed the port.

## Several devices

Every tool except `list_devices`, `list_received_files` and `wait` takes an optional `device_id`. `get_device_info`
also reports `streamCodec` and the received stream size (`screenWidthPixels` x `screenHeightPixels`). It can be left out
when one device is connected. With several, a call without it fails with a message that lists every device's name,
family and id. `list_devices` and `get_device_info` include `family` (`iphone` or `ipad`) and `is_locked`.

## Coordinates

All positions are device **points** (not pixels), with the origin at the top left of the screen as it is held now.
`get_device_info` gives the size in points. `get_ui_tree` gives each element's frame and centre in points, ready for
`tap`. If you only have a screenshot, convert: `points = pixels * (width in points / screenshot width)`.

In landscape, WebDriverAgent reports system UI (alerts, the Screen Sharing sheet) in portrait points while the app is
in landscape points. `get_ui_tree` detects those subtrees (a full-screen root or window, or an alert or sheet, that is
taller than wide while the screen is wide) and converts their frames, so every reported centre can be tapped. It adds
a note when it converted anything. `tap_element` needs no coordinates at all.

## Instructions sent to agents

The server's `initialize` result includes these instructions:

- Take a screenshot before every action and after it, and check that the screen changed as expected.
- Prefer `get_ui_tree` and tap element centres, or `tap_element` by text. Use screenshot positions only when the tree
  has nothing useful.
- If there is no screen picture, call `start_screen_share`. If the device is locked, ask the user to unlock it; never
  type a passcode.
- **Camera privacy:** call `camera_frame` (and `start_camera`) only when the user asked to look at or use the camera.
- Use `wait` after launching apps or while content loads.
- If the Agent Bridge is not reachable, ask the user to start it. Screenshots still work without it.

## Tools

| Tool | Arguments | Returns | Needs Agent Bridge |
|------|-----------|---------|--------------------|
| `list_devices` | none | JSON list: id, name, family, model, screen size, orientation, live streams, lock state, Agent Bridge URL and status | no |
| `get_device_info` | `device_id` | JSON for one device | no |
| `screenshot` | `max_width` (default 1024) | PNG of the screen, plus a line saying where it came from | no (better with) |
| `camera_frame` | `max_width` (default 1024) | JPEG of the latest camera frame. Only when the user asked for the camera | no |
| `get_ui_tree` | `max_elements` (default 400) | Visible elements: type, text, frame, centre (system UI fixed for landscape) | yes |
| `tap` | `x`, `y` | Text | yes |
| `tap_element` | `label`, optional `type` (Button, Cell...), optional `index` | Taps the element with that label, name or value | yes |
| `double_tap` | `x`, `y` | Text | yes |
| `long_press` | `x`, `y`, `duration_ms` (default 1000) | Text | yes |
| `swipe` | `from_x`, `from_y`, `to_x`, `to_y`, `duration_ms` (default 300) | Text | yes |
| `type_text` | `text` (`\n` is Return) | Text | yes |
| `press_button` | `button`: `home`, `volumeUp` or `volumeDown` | Text | yes |
| `system_action` | `action`: `home`, `app_switcher`, `control_center`, `notification_center`, `spotlight`, `lock` | Text | yes (or fast touch) |
| `get_orientation` | none | `portrait`, `landscape_left`, `landscape_right` or `portrait_upside_down` | yes |
| `set_orientation` | `orientation` (one of the above) | Text; says if the app doesn't rotate or Rotation Lock is on | yes |
| `get_camera_capabilities` | none | JSON: lenses, zoom, Cinematic and blur, Center Stage, focus, exposure, light, resolutions, frame rates, HDR, stabilization, Pro fields, current values. Only when the user asked | no |
| `set_camera` | any of: `lens`, `zoom`, `cinematic`, `aperture`, `center_stage`, `focus_x`/`focus_y`, `exposure_bias`, `lock_focus_exposure`, `lock_white_balance`, `torch`, `resolution`, `frame_rate`, `hdr`, `stabilization`, `show_video_effects`, `exposure_mode`, `iso`, `shutter`, `focus_mode`, `lens_position`, `white_balance`, `temperature`, `tint`, `color_space` | The new state; unsupported parts are skipped and named. Only when the user asked | no |
| `press_shortcut` | `key`, `modifiers` (`command`, `shift`, `option`, `control`) | Best effort hardware-keyboard shortcut | yes |
| `launch_app` | `bundle_id` | Text | yes |
| `list_apps` | none | JSON of running apps (WebDriverAgent cannot list every installed app) | yes |
| `start_screen_share` | none | Starts sharing with no touch on the device | yes |
| `stop_screen_share` | none | Stops sharing | no |
| `start_camera` | `position`: `front` (default) or `back` | Turns the device camera on (the device app must be open) | no |
| `stop_camera` | none | Turns it off | no |
| `get_clipboard` | none | Plain text on the device clipboard | yes |
| `set_clipboard` | `text` | Puts text on the device clipboard | yes |
| `send_file_to_ipad` | `path`, or `name` + `content_base64` (up to 20 MB) | Sends a file to the device app (Files, Device Mirroring, Received) | no (yes to bring the app forward) |
| `list_received_files` | none | Files the devices sent to the Mac, newest first | no |
| `wait` | `ms` (max 10000) | Text | no |

Notes:

- Touches, swipes, long presses, buttons and system gestures use **fast touch** (CoreDevice HID, about 30 ms) when it
  is set up for the device, else the Agent Bridge (about 1.3 s). The reply says which, e.g. "(via fast touch
  (CoreDevice))". Typing, the element tree, `tap_element`'s search, rotation and the clipboard use the Agent Bridge.
- Action tools reply as soon as the input was sent (a tap over fast touch takes about 35 ms). Take a screenshot afterwards to see the result; animations may need a moment.
- With fast touch, system gestures use quick shapes: App Switcher is one swipe up to 60% of the height in 250 ms, a 350 ms hold, then lift; Control Center, Notification Center and Spotlight swipes take 200 ms. Over the Agent Bridge they keep the slower verified shapes. For tuning on a device: `defaults write <Mac bundle id> DMSwitcherStop 0.6` (also DMSwitcherMoveMs, DMSwitcherHoldMs, DMEdgeSwipeMs, DMHomeSettleMs).
- `screenshot` uses the live stream frame (iOS sends frames only when the screen changes, so an older frame is usually
  still right). Only when there is no frame, or it is more than 10 s old, does it take WebDriverAgent's screenshot,
  which takes seconds. The text says "from the live stream" or "from the Agent Bridge".
- `system_action` gestures are computed from the current screen size for the device family, so portrait and landscape
  both work. `app_switcher` checks that the switcher opened and retries once with a longer hold. `spotlight` goes to
  the Home Screen first. `notification_center` is best effort.
- `start_screen_share`: remembers the app in front, opens the device app, taps its broadcast button (accessibility id
  `broadcastPicker`), taps "Start Sharing" (or "Start Broadcast") in the system sheet, waits for the picture, closes
  the leftover Screen Sharing panel by tapping outside it, and returns to the app that was in front. It also accepts a
  leftover "Live Broadcast ... has stopped" alert first. It never presses Home.
- `send_file_to_ipad` works for iPhone too. The Mac app is sandboxed: `path` must be somewhere it can read (put the
  file in `~/Downloads`), or send the bytes with `content_base64`. Files up to 2 GB.
- Locked device: tools that need the screen say "The device is locked. Unlock it with Face ID, Touch ID or the
  passcode; mirroring resumes on its own." The Mac only wakes the screen (`POST /wda/unlock`); it never types a passcode.

## Errors

Problems come back as a normal tool result with `isError: true` and a sentence that says what to do, for example:

- `No device is connected. On the iPhone or iPad, open Device Mirroring and pair with this Mac.`
- `The device is connected but no screen picture has arrived yet. Call start_screen_share ...`
- `Agent Bridge (WebDriverAgent) is not reachable at http://192.168.1.23:8100 ... Start it with scripts/install-agent-bridge.sh ...`

Protocol problems (bad JSON, unknown method) use JSON-RPC errors (`-32700`, `-32601`, `-32602`).
A missing or wrong token gets HTTP 401.

## How the tools map to WebDriverAgent

Checked against `appium-webdriveragent` 17.2.1:

| Tool | WebDriverAgent route |
|------|----------------------|
| `tap` | `POST /session/:id/wda/tap` `{x, y}` |
| `tap_element` | `POST /session/:id/elements` (predicate string), then `POST /session/:id/element/:uuid/click`; system UI in landscape is tapped at its fixed centre |
| `double_tap` | `POST /session/:id/wda/doubleTap` `{x, y}` |
| `long_press` | `POST /session/:id/wda/touchAndHold` `{x, y, duration}` |
| `swipe`, `system_action` gestures | `POST /session/:id/actions` (W3C touch pointer) |
| `type_text` | `POST /session/:id/wda/keys` `{value: [text]}` |
| `press_shortcut` | `POST /session/:id/wda/element/0/keyboardInput` `{keys: [{key, modifierFlags}]}` |
| `press_button`, `system_action` home | `POST /wda/homescreen`, or `POST /session/:id/wda/pressButton` `{name}` |
| `system_action` lock | `POST /wda/lock` |
| `launch_app` | `POST /session/:id/wda/apps/launch` `{bundleId}` |
| `list_apps` | `GET /session/:id/wda/apps/list` |
| `get_ui_tree` | `GET /session/:id/source?format=json`, plus `GET /orientation` and `GET /session/:id/window/size` |
| `get_clipboard`, `set_clipboard` | `POST /wda/getPasteboard`, `POST /wda/setPasteboard` (base64, `plaintext`) |
| `screenshot` fallback | `GET /screenshot` |
| (status, lock, orientation) | `GET /status`, `GET /wda/locked`, `GET /orientation`, polled every 5 s by the Mac app |
| (wake) | `POST /wda/unlock` |
| (start sharing) | `GET /wda/activeAppInfo`, `POST /session/:id/wda/apps/activate` |

The Mac creates a session with `POST /session` when needed and makes a new one if WebDriverAgent forgets it.
