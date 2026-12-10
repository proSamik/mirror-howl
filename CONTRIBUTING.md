# Contributing

Thanks for helping. Bug reports, fixes and new ideas are all welcome.

## Before you start

- For a big change, open an issue first so we can agree on the approach.
- Keep pull requests small and about one thing.

## Project layout

| Path | What it is |
|------|------------|
| `MirrorHowlKit/` | Swift package shared by all targets: wire protocol, pairing, files, coordinate mapping, device frames, gestures, MCP JSON-RPC, Mac camera logic, the CoreDevice protocol (RemoteXPC, Indigo HID and keys, apps, screenshots, clipboard, lock state, orientation), text recognition for agents. Has unit tests (Swift Testing). |
| `Apps/MirrorHowl/` | iPhone and iPad app: pairing, broadcast button, camera, files. |
| `Apps/MirrorHowlBroadcast/` | ReplayKit broadcast upload extension: screen to H.264 to the Mac. |
| `Apps/MirrorHowlShared/` | Code used by both the device app and the extension (connection, encoder, settings). |
| `Apps/MirrorHowlMac/` | Mac app: receiver, decoder, device windows, MCP server host, Mac camera feeder, settings. |
| `Apps/MirrorHowlCamera/` | Core Media IO camera extension ("Mirror Howl Camera"), embedded in the Mac app. |
| `mcp/` | Zero-dependency Node stdio proxy for the MCP server, and its test. |
| `docs/` | Protocol and MCP tool reference. |
| `project.yml` | xcodegen spec. The `.xcodeproj` is generated and not committed. |

## Build and test

```sh
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig   # only needed to run on devices
xcodegen generate
xcodebuild -project MirrorHowl.xcodeproj -scheme MirrorHowl -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project MirrorHowl.xcodeproj -scheme MirrorHowlMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
(cd MirrorHowlKit && swift test)
node mcp/test/proxy.test.mjs
```

All of these must pass before a pull request is merged.

## Rules

- **Never commit a Team ID, certificate, provisioning profile, token or other secret.** Personal signing goes in
  `Config/Signing.local.xcconfig`, which is git-ignored.
- Swift 6 with strict concurrency. No new warnings.
- No third-party dependencies in the apps or `MirrorHowlKit` unless we agree on it in an issue first. The Node proxy stays
  dependency-free.
- Put logic that can be tested in `MirrorHowlKit` and add tests for it.
- If you change the wire protocol, update `docs/protocol.md` and bump `MirrorProtocol.version` when old apps would break.
- If you add or change an MCP tool, update `docs/mcp-tools.md`.
- Write docs and UI text in plain, simple English.
- Test on a real iPhone or iPad when you touch the broadcast extension, the encoder, input mapping or the CoreDevice services, and say so in
  the pull request.

## License

By contributing you agree that your work is licensed under the GNU AGPL-3.0, like the rest of the project.
