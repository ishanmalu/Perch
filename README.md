<div align="center">

<img src="docs/perch-icon.png" width="96" alt="">

# Perch

**Everything your menu bar was missing.**

Clipboard history, window tiling, a better Alt-Tab, monitor controls<br>
and a clear look at what your Mac is doing. One small app.

[**Download**](../../releases/latest) · [Website](https://perch.ishanmalu.dev/) · [What's new](CHANGELOG.md) · [Contribute](CONTRIBUTING.md)

[![CI](https://github.com/ishanmalu/Perch/actions/workflows/ci.yml/badge.svg)](https://github.com/ishanmalu/Perch/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/ishanmalu/Perch?color=black&label=release)](../../releases/latest)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black)
[![MIT](https://img.shields.io/badge/licence-MIT-black)](LICENSE)

<img src="docs/shots/clipboard-light.png#gh-light-mode-only" width="720" alt="Perch's clipboard window: a searchable list with a preview of the selected clip">
<img src="docs/shots/clipboard-dark.png#gh-dark-mode-only" width="720" alt="Perch's clipboard window: a searchable list with a preview of the selected clip">

</div>

## Install

```bash
curl -fsSL https://perch.ishanmalu.dev/install.sh | bash
```

This gets the latest release, checks it against its published checksum, installs it
and opens it. You can [read the script](docs/install.sh) first. Then press `⌃⌥Space`.

Perch needs macOS 14 or later, on Apple silicon or Intel. The download is about 5 MB.

<details>
<summary><b>Download it yourself</b></summary>

1. Get `Perch-x.y.z.dmg` from the [latest release](../../releases/latest).
2. Open it and drag Perch to Applications.
3. Clear the download flag, then open Perch:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Perch.app
   ```

Step 3 is needed because Perch is signed but not notarized, which takes a paid Apple
Developer account. To avoid the terminal, open Perch, dismiss the warning, then click
**Open Anyway** under **System Settings → Privacy & Security**.

</details>

<details>
<summary><b>Homebrew</b></summary>

```bash
brew tap ishanmalu/tap
brew trust ishanmalu/tap
brew install --cask perch
xattr -dr com.apple.quarantine /Applications/Perch.app
```

Homebrew asks you to trust any tap that isn't its own. The last line is needed because
Perch isn't notarized.

</details>

<details>
<summary><b>Build it</b></summary>

```bash
git clone https://github.com/ishanmalu/Perch.git
cd Perch
Scripts/install.sh
```

You need Swift 6. The Command Line Tools are enough.

</details>

## What it does

**Clipboard.** `⌘⇧V` opens everything you copied. Search text, links, app names and the
words inside images. Paste with formatting or without, or paste several clips in turn.

**Windows.** Halves, thirds, quarters and full screen, from the keyboard or by dragging to
an edge. Layouts tile several windows at once, and workspaces bring back a whole desk.

**Switcher.** `⌥Tab` moves between windows instead of apps. Tap to jump back, hold to
choose, type to filter.

**Displays.** Brightness, contrast, volume and input on external monitors, plus
resolution, refresh rate and saved setups. Night mode warms the screen.

**System.** Processor, graphics, memory, disk, battery, network and sound, with the apps
using the most. Keep one figure in the menu bar if you like.

<div align="center">
<img src="docs/shots/panel-screen-light.png#gh-light-mode-only" width="250" align="top" alt="Screen tab: window layouts, brightness and night mode">
<img src="docs/shots/panel-tools-light.png#gh-light-mode-only" width="250" align="top" alt="Tools tab: focus timer, tools and switches">
<img src="docs/shots/panel-system-light.png#gh-light-mode-only" width="250" align="top" alt="System tab: processor use by core and by app">
<img src="docs/shots/panel-screen-dark.png#gh-dark-mode-only" width="250" align="top" alt="Screen tab: window layouts, brightness and night mode">
<img src="docs/shots/panel-tools-dark.png#gh-dark-mode-only" width="250" align="top" alt="Tools tab: focus timer, tools and switches">
<img src="docs/shots/panel-system-dark.png#gh-dark-mode-only" width="250" align="top" alt="System tab: processor use by core and by app">
</div>

**Also in the box:** screenshots with text reading and mark-up, screen recording to MP4 or
GIF, snippets, a focus timer, keep awake, a battery charge limit on Macs that support one,
disk clean, an app uninstaller, and modes for wiping your screen, keyboard and trackpad.

## Shortcuts

| Press | To |
| --- | --- |
| `⌃⌥Space` | Open Perch |
| `⌘⇧V` | Open clipboard history |
| `⌥Tab` | Switch window |
| `⌃⌥←` `→` | Left or right half. Press again for ⅓ and ⅔ |
| `⌃⌥↩` | Fill the screen |
| `⌃⌥⌫` | Put the window back |
| `⌃⌥⇧4` | Take a screenshot, record or mark up |

You can change all of them in Settings → Shortcuts. If one does nothing, another app may
already be using it.

<details>
<summary><b>All shortcuts</b></summary>

| Press | To |
| --- | --- |
| ``⌃⌥` `` | Search windows by title |
| `⌃⌥↑` `↓` | Top or bottom half |
| `⌃⌥U` `I` `J` `K` | Quarters: top left, top right, bottom left, bottom right |
| `⌃⌥D` `F` `G` | Left, centre or right third |
| `⌃⌥C` | Centre without resizing |
| `⌃⌥⇧←` `→` | Move to the previous or next display |
| `⌃⌥=` `-` | Brightness up or down |
| `⌃⌥N` | Night mode |
| `⌃⌥⇧P` | Start or stop a focus block |
| `⌃⌥⇧S` | Clean the screen |
| `⌃⌥⇧L` | Clean the keyboard |
| `⌃⌥⇧T` | Clean the trackpad |
| `⌃⌥⇧B` | Show or hide menu bar icons (macOS 26 and earlier) |

</details>

<details>
<summary><b>In the clipboard window</b></summary>

| Press | To |
| --- | --- |
| `↩` or `⌘1` to `⌘9` | Paste with formatting |
| `⇧↩` | Paste plain text, or the words found in an image |
| `⌘C` | Copy without pasting |
| `⇧↓` or ⌘-click | Select several, then `↩` pastes them together |
| `⌥↩` with several selected | Paste the next one with each `⌘V` |
| `⇥` | Next filter |
| `⌘P` `⌘E` `⌘⌫` `⌘Z` | Pin, edit, delete, undo a delete |

</details>

## Permissions

All of them are optional. Perch asks when you use something that needs one.

| Permission | Used for |
| --- | --- |
| Window control | Tiling, the switcher, cleaning modes, snippets, and pasting for you |
| Screen Recording | Screenshots, recording, and previews in the switcher |
| Calendar | Your next meeting beside the focus timer |

Window control is called **Accessibility** up to macOS 26, **Device Control and Data
Access** from 27.0 to 27.2, and **System & App Protection Override** from 27.3. All are
under System Settings → Privacy & Security.

## Privacy

- **No account and no tracking.** Perch uses the network for update checks and the speed
  test, when you ask for them or turn on daily checks.
- **Your clipboard stays on your Mac**, in files only your account can read. They are not
  encrypted. Private copies from password managers are skipped, and so is anything that
  looks like a key.
- **Keystrokes are never recorded.** Cleaning mode throws them away. Snippets, if you turn
  them on, hold the last 48 characters in memory.
- **Cleaning only moves things to the Trash**, and refuses system folders and your own.

[SECURITY.md](SECURITY.md) has the detail. Any copy can check itself:

```bash
/Applications/Perch.app/Contents/MacOS/Perch --selftest
```

## Good to know

- **The first launch takes an extra step**, because Perch isn't notarized yet.
- **No icon in the menu bar?** `⌃⌥Space` still works. On macOS 26 and later, check that
  Perch is on under System Settings → Menu Bar.
- **Some monitors don't accept brightness commands.** Perch dims those with an overlay.
- **The charge limit** can be passed while the Mac sleeps on power.
- **Full-screen and Stage Manager windows** can't be tiled, since macOS places them.
- **The clipboard is checked every 0.75 seconds**, as macOS doesn't announce copies. A clip
  can show the wrong app if you switch at that moment.

To update, press **Check** at the bottom of the panel, or run `brew upgrade --cask perch`.

## Contribute

Bug reports, ideas and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) is
short: how to build and test, what fits, and how the code is laid out.

Perch is [MIT licensed](LICENSE). It's written in Swift with no dependencies.
