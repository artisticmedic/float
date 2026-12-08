# Flotilla

Flotilla (Tim's Fantastically Fabulous Fleet Flotilla) lives in your Mac menu bar and fans every open Chrome window out into a full-screen numbered grid. Press a number or click a tile to bring that exact window to the front.

Flotilla finds Google Chrome (stable, beta, dev, canary, and app or PWA windows) and Chrome for Testing. Each separate Chrome process, including separate profiles and `--user-data-dir` instances, gets its own tile.

## Install

> Not released yet. The download and Homebrew links go live with the first release.

Download the disk image from [Releases](https://github.com/artisticmedic/flotilla/releases), open it, and drag Flotilla to Applications. Flotilla needs an Apple silicon Mac and macOS 26 or later.

With Homebrew:

```sh
brew install --cask artisticmedic/tap/flotilla
```

## Permissions

Flotilla asks for two macOS permissions. While the first is off, a setup window opens at launch with both; the same items are in the menu bar menu.

- **Accessibility** (called **Device Control and Data Access** in System Settings on macOS 27) lets Flotilla list your Chrome windows and bring the one you pick to the front. **Open Settings** takes you to the list; switch Flotilla on and it notices without a relaunch.
- **Screen Recording** is optional. It shows a picture of each window in the grid; without it the cards are text only and switching still works. **Turn On** asks macOS for it. Then open **Screen & System Audio Recording** in System Settings, switch Flotilla on (add it with **+** if it isn't listed), and relaunch Flotilla so it can check again (System Settings offers **Quit & Reopen**).

## Shortcuts and URLs

Two global shortcuts work from any app:

- **⌃⌥⇧⌘C** opens the grid. Press it again to close it.
- **⌃⌥⇧⌘R** jumps straight to the Chrome window you visited last, without opening the grid.

While the grid is open:

- **1–9** or a click on a tile brings that window to the front and closes the grid.
- **Esc** or a click on the background closes the grid.

Click a tile's title to rename it, right-click a tile to give it a status label, or drag tiles to reorder the grid. **Reset Grid Order** in the menu clears saved positions. Change either shortcut under **Keyboard Shortcuts…**.

Scripts and launchers can use two URLs:

```sh
open flotilla://show
open flotilla://recent
```

## Terminal labels

With **cmux 1.0** or **Rex**, a Chrome window started from a terminal session (for example by a coding agent) is labelled with that tab or pane's name, and shows the local dev-server port its session is serving. Neither terminal is required; without them, tiles use the Chrome window title.

## Build from source

You need an Apple silicon Mac, macOS 26 or later, Xcode 26, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
xcodegen generate
xcodebuild -scheme Flotilla -destination 'platform=macOS' -configuration Debug build
```

The build is signed ad hoc unless you add your own identity. Ad-hoc builds run, but macOS asks for Accessibility and Screen Recording again after every rebuild. To keep the grants, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` (git-ignored) and fill in an identity from `security find-identity -v -p codesigning`.

`Tools/checks.sh` runs the headless checks. `Tools/snapshot.sh <out dir>` renders the grid to PNGs without putting anything on screen.

## How it raises windows

Flotilla runs outside the App Sandbox so it can read and raise other apps' windows. It uses the public Accessibility API first. When macOS declines to activate the window, it falls back to private window APIs (`_AXUIElementGetWindow`, `_SLPSSetFrontProcessWithOptions`, `SLPSPostEventRecordTo`), loaded with `dlsym`. If a symbol is missing on your macOS version, Flotilla stays on the public path.

## Credits and license

The window-raising fallback uses the SkyLight activation technique documented by [yabai](https://github.com/asmvik/yabai) and [AltTab](https://github.com/lwouis/alt-tab-macos).

Flotilla is released under the [MIT License](LICENSE).
