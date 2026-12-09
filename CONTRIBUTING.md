# Contributing

Thanks for helping. Bug reports, fixes and new ideas are all welcome.

## Before you start

- For a big change, open an issue first so we can agree on the approach.
- Keep pull requests small and about one thing.

## Project layout

| Path | What it is |
|------|------------|
| `MirrorKit/` | Swift package shared by all targets: wire protocol, pairing, files, coordinate mapping, device frames, gestures, MCP JSON-RPC, WebDriverAgent client, Mac camera logic. Has unit tests (Swift Testing). |
| `Apps/MirrorPad/` | iPhone and iPad app: pairing, broadcast button, camera, files. |
| `Apps/MirrorPadBroadcast/` | ReplayKit broadcast upload extension: screen to H.264 to the Mac. |
| `Apps/PadShared/` | Code used by both the device app and the extension (connection, encoder, settings). |
| `Apps/MirrorMac/` | Mac app: receiver, decoder, device windows, MCP server host, Mac camera feeder, settings. |
| `Apps/MirrorCamera/` | Core Media IO camera extension ("Device Mirroring Camera"), embedded in the Mac app. |
| `helper/` | `devicemirroring-hid.py`, the fast-touch helper (CoreDevice HID through pymobiledevice3), started by the Mac app per device. |
| `mcp/` | Zero-dependency Node stdio proxy for the MCP server, and its test. |
| `scripts/` | Installers: the Agent Bridge (WebDriverAgent) and the fast-touch helper. |
| `docs/` | Protocol and MCP tool reference. |
| `project.yml` | xcodegen spec. The `.xcodeproj` is generated and not committed. |

## Build and test

```sh
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig   # only needed to run on devices
xcodegen generate
xcodebuild -project DeviceMirroring.xcodeproj -scheme MirrorPad -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project DeviceMirroring.xcodeproj -scheme MirrorMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
(cd MirrorKit && swift test)
node mcp/test/proxy.test.mjs
```

All of these must pass before a pull request is merged.

## Rules

- **Never commit a Team ID, certificate, provisioning profile, token or other secret.** Personal signing goes in
  `Config/Signing.local.xcconfig`, which is git-ignored.
- Swift 6 with strict concurrency. No new warnings.
- No third-party dependencies in the apps or `MirrorKit` unless we agree on it in an issue first. The Node proxy stays
  dependency-free.
- Put logic that can be tested in `MirrorKit` and add tests for it.
- If you change the wire protocol, update `docs/protocol.md` and bump `MirrorProtocol.version` when old apps would break.
- If you add or change an MCP tool, update `docs/mcp-tools.md`.
- Write docs and UI text in plain, simple English.
- Test on a real iPhone or iPad when you touch the broadcast extension, the encoder or the Agent Bridge mapping, and say so in
  the pull request.

## License

By contributing you agree that your work is licensed under the GNU AGPL-3.0, like the rest of the project.
