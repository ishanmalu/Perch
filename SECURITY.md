# Security

Perch is a personal macOS utility, distributed as a signed DMG
that Apple has notarized. It holds capabilities worth scrutinising: it can read window titles, read
the clipboard, and intercept keyboard and trackpad input.

## What the app can and cannot do

| Capability | How it is used | Bounded by |
| --- | --- | --- |
| Window control (called Accessibility before macOS 27) | Read window frames, titles, and app names; set frames; press `⌘V` after you pick a clip; type a snippet | Never reads window contents |
| Screen Recording | Screenshots, screen recording, and window previews in the Alt-Tab switcher | Optional. Previews are captured only while the switcher is on screen and are never written to disk |
| Event tap | Swallow keys, media keys and trackpad gestures during cleaning | Counts events only; key codes are discarded, never stored or logged. In trackpad mode keyboard events pass through untouched so the unlock shortcut can reach Perch |
| Key monitor | Notice snippet triggers, only if you turn snippets on; notice `⌘V` while you paste several clips in turn | The last 48 characters are held in memory and never written. Nothing is seen while macOS has Secure Input on |
| Pasteboard | Record clipboard history, including text read from copied images on this Mac | Local files, `0600`; private and temporary types, ignored apps, and credential-shaped strings are skipped (in text up to 8,000 characters). A setting, off by default, keeps credential-shaped strings; copies that a password manager marks private are never kept |
| Root helper | Hold the battery at your charge limit, only if you turn it on | Installed after an administrator prompt. Does nothing else, and trusts only a settings file owned by you |
| Filesystem | Measure and clear cache folders | Path guard + `trashItem` only; nothing is unlinked |
| Private `DisplayServices` | Built-in display brightness | Resolved via `dlsym`; falls back to a software overlay if absent |
| Private `IOAVService` | Monitor controls over DDC | Resolved via `dlsym`; falls back to a software overlay if absent |
| Private `_AXUIElementGetWindow` | Tell two windows of one app apart | Resolved via `dlsym`; falls back to comparing position and title |
| Network | Update check and speed test, both manual unless you turn on a daily update check | The update check uses `api.github.com` plus GitHub's asset CDN. The speed test downloads a block of bytes from `speed.cloudflare.com` and only when you press Run — no account, no key, nothing sent about you. Nothing else contacts the network. No analytics, no telemetry |

## Installing an update in place

Replacing your own bundle from the network is a capability worth being careful
with, so it is worth being exact about what makes it safe here.

The published checksum is **not** what makes it safe. It travels from the same
release over the same connection as the download, so it proves the bytes
arrived intact and nothing more.

The control that matters is the code signature. Before anything is moved, the
downloaded app must satisfy the **running app's own designated requirement**,
which pins the signing certificate. Whoever substituted the download cannot
produce a bundle signed with that key, so a swapped app is refused while the
working copy is still untouched. The check runs twice: once on the app inside
the image, and again on the staged copy after the quarantine flag is cleared.

Everything is staged before anything is replaced, and the old bundle is kept
until the new one is in place. A failure at any step — mount, verification,
copy, move — leaves the app exactly as it was. An app that cannot write to its
own directory, or that is running from a disk image, does not attempt this at
all. It makes the same signature check, then reveals the download in Finder. A
download that fails the check is deleted, never handed over.

Perch runs these system binaries to do it, from fixed paths: `hdiutil` to mount
the image, `ditto` to copy the bundle with its signature intact, `chmod` to
remove write access for other accounts, `xattr` to clear the quarantine flag
from a build it has just verified, and a short `sh` script that waits for the
old copy to quit and opens the new one. Their only arguments are Perch's own
paths and process number.

## Other programs Perch runs

All are part of macOS and run from fixed paths:

| Program | When |
| --- | --- |
| `system_profiler` | Reading battery health |
| `shasum` | Checking a copy of the charge-limit helper |
| `launchctl print` | Checking that the charge-limit helper is running |
| `shortcuts` | Running the Focus shortcuts you chose, if any |
| An administrator shell script | Installing or removing the charge-limit helper, after you enter your password |

## Deliberate design choices

- **The event tap is the highest-risk surface.** It is created only for a
  cleaning session and torn down on completion, on `Esc`-hold, on app
  termination, and by an independent `DispatchQueue` failsafe that runs even if
  the main run loop is starved. The callback never retains event contents.
- **Disk targets are validated in the model, not the view.** `PathGuard` runs at
  both scan and clean time, so editing `UserDefaults` by hand cannot widen the
  blast radius.
- **Updates are applied only when you ask**, and only if the new app passes the
  signature check described above. Nothing installs in the background.
- **Window previews are captured on demand, not continuously.** Screen Recording
  is only used while the switcher is open, one capture per listed window, and
  the images live in memory for the life of that switcher session. Nothing is
  written to disk. Decline the permission and the switcher uses app icons.
- **Clipboard history is not encrypted.** Encrypting it with a key that also
  lives on the same disk would be theatre. It is instead permission-restricted
  and filtered, and documented as plaintext so you can decide accordingly.

## Gatekeeper status

Releases since 1.11.0 are **signed with an Apple Developer ID and notarized by
Apple**, so a fresh download opens without an extra step:

```
$ spctl -a -t exec -vv /Applications/Perch.app
/Applications/Perch.app: accepted
source=Notarized Developer ID
$ codesign -dv /Applications/Perch.app
TeamIdentifier=33CCR6MWX8
```

That ties Perch to an identity Apple has verified, and means Apple has scanned
the build for known malware. It is not a review of what Perch does. Releases up
to 1.10.2 were signed with the project's own certificate and not notarized.

## Verifying a build

```bash
shasum -a 256 Perch-1.0.0.dmg          # compare against SHA256SUMS.txt
codesign --verify --deep --strict --verbose=2 /Applications/Perch.app
spctl -a -t exec -vv /Applications/Perch.app
/Applications/Perch.app/Contents/MacOS/Perch --selftest
```

Perch's source is not public, so these checks show who built a copy and that it
was not changed. They do not show what the code does.

## Reporting

Open an issue, or for anything you would rather not post publicly, use GitHub's
private vulnerability reporting on this repository.
