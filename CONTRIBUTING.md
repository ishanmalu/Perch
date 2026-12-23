# Contributing to Perch

Thanks for helping. Small, focused changes are the easiest to review and merge.

## Build and test

You need macOS 14 or later and Swift 6. Full Xcode is not required.

```bash
swift build
.build/debug/Perch --selftest
```

`Scripts/install.sh` builds Perch, tests it and installs it over the copy in
Applications. Run `Scripts/setup-signing-identity.sh` once first, or macOS will ask
for permissions again after every build.

## Find your way around

```
Sources/Perch/
  Core/        settings store, shortcuts, notices, login item, updater
  Windows/     tiling, layouts, workspaces, switcher
  Clipboard/   history, search, storage, pasting, snippets
  Screen/      displays, brightness, night mode, screenshots, recording, cleaning
  System/      readings, disk clean, uninstaller, keep awake, speed test
  Battery/     health and the charge limit
  Focus/       focus timer and next meeting
  UI/          the panel, Settings and shared styles
```

| Command | What it does |
| --- | --- |
| `.build/debug/Perch --render-ui <folder>` | Draws every panel, light and dark, on sample data |
| `.build/debug/Perch --try-clipboard` | Types into the real clipboard window, on sample clips |
| `Scripts/build-app.sh` | Builds a signed `Perch.app` for both kinds of Mac |
| `Scripts/make-dmg.sh <version>` | Wraps that in a DMG |

The checks ship inside the app because XCTest needs full Xcode. CI runs them on the debug
build and on the finished app.

## What fits

Perch aims to be small and quiet. A change fits if it:

- does one everyday job well, and works without reading a manual
- does nothing in the background while it is turned off
- asks for a permission only when someone uses it
- keeps everything on the Mac, with no account and no tracking
- adds no dependencies

For a new feature, please open an issue before writing it. Some good ideas still
don't belong here, and it's better to find out early.

## Pull requests

1. Branch from `dev`.
2. Put logic that can be tested without the screen in a small function, and add a
   check for it in `Sources/Perch/SelfTest.swift`.
3. For interface changes, include a picture. `--render-ui <folder>` draws the panels
   in light and dark.
4. Write interface text in plain words, and check it with VoiceOver if you can.

Only submit code you wrote or may share under the [MIT licence](LICENSE). Several
similar apps use the GPL, and their code can't be copied here.

## Security problems

Please don't open a public issue. [SECURITY.md](SECURITY.md) explains how to report
one privately.

## Releasing

For maintainers. `main` is always ready to release, and changes reach it by pull request.

1. Move the changelog's Unreleased notes under the new version, and put that version in
   `docs/index.html`.
2. Tag `v<version>` on `main` and push the tag. The workflow builds, tests and publishes
   the DMG with its checksum.
3. Run `Scripts/publish-cask.sh <version>` to update Homebrew.

[docs/NOTARIZING.md](docs/NOTARIZING.md) covers turning on notarization.
