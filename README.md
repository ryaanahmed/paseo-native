# Paseo Native (stripped fork)

A stripped fork of [gavinguo521/paseo-native](https://github.com/gavinguo521/paseo-native), an unofficial
SwiftUI client for [Paseo](https://paseo.sh) on Mac, iPhone and iPad. It is not affiliated with the Paseo project.
The interface is in English and Simplified Chinese and follows the system language.

<p align="center"><img src="docs/images/en/mac-session.png" width="820" alt="Mac"></p>

The app is only a client of Paseo daemons you already run. It talks to those daemons over a direct address or the
Paseo relay and to nothing else, and it never installs, starts, stops, updates or replaces a daemon.

## What this fork removes

- Plugin installation, uninstall, enable and disable, and the upstream author's plugin views (usage ring, turn
  speed, next-message suggestion, task board, title style). Settings → Machines lists installed plugins read-only.
- Skill installation into the host's agent configuration.
- Local daemon management: running the daemon from this app, switching back to the official app, daemon restart and
  daemon update. The daemon settings page still reads and edits the daemon configuration through the protocol.
- The update check against GitHub releases.
- Bark notifications, schedule-result pushes and the presence reporter, which all depended on the author's
  `live-activity` daemon plugin.
- The Apple Watch app, the widget extension and Live Activities.
- Mermaid rendering, which loaded a script from jsDelivr; Mermaid blocks show as code. Rendered HTML previews run
  under a content security policy that blocks network loads, and timeline images load only from the daemon or
  local files.
- Release, notarization and TestFlight scripts, and the environment-variable scroll and session-switch benchmarks.

## Getting started

- **A daemon runs on this Mac**: Add machine → 直连地址 (direct address) → `localhost:6767`.
- **Another computer, or on iPhone / iPad**: run `paseo daemon pair` there, then Add machine → 配对链接 (pairing
  link) and paste it, or scan the QR code. Enter the daemon password if it has one.

Pairing links go through the Paseo relay and are end-to-end encrypted; a link is a key to that machine and is stored
only in the Keychain. The Mac app is not sandboxed so it can show local files referenced in replies.

Sent images are stored on the connected host through the existing connection, with per-message references in
`~/.paseo/native-message-images/v1` for other native clients to restore.

## Building and installing on a Mac

1. Install Xcode 26 and `brew install xcodegen`.
2. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and set `DEVELOPMENT_TEAM` and
   `PASEO_BUNDLE_ID`. The file is ignored by Git.
3. Run `scripts/install-mac.sh`. It builds the Release configuration, installs `/Applications/Paseo Native.app`
   and opens it. It never touches the official `/Applications/Paseo.app`.

Command-line builds need `-skipPackagePluginValidation` for SwiftTerm's build plugin.

## Running tests

From the checkout root on a Mac:

```sh
swift test --package-path PaseoKit
xcodegen generate
xcodebuild -project Paseo.xcodeproj -scheme PaseoTests -destination platform=macOS \
  -configuration Debug -derivedDataPath build.noindex/dbg -skipPackagePluginValidation \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  -testLanguage zh-Hans -testRegion CN -parallel-testing-enabled NO \
  "-skip-testing:PaseoTests/ResponsivenessTests/reportLargeFileAndPreserveNativeSelection()" test
```

The `PaseoTests` scheme loads `PaseoUI.framework` through `xctest`. It uses a separate preferences suite and
process-local test host credentials. The Chinese locale matches the interface assertions. The command retains
the existing exclusion for the large-file performance report, which can stall in Debug.

Build the app with the `Paseo` scheme. Use the `PaseoMobile` scheme for hosted iOS tests on a simulator.

`PaseoKit/` holds the protocol layer and the `paseo-probe` command-line probe. `App/` holds the SwiftUI layer and
the app entry point.

## License

[Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for attributions.
