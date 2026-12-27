# MacBits

MacBits is a native macOS menu bar app for small, toggleable macOS utilities, with an optional window for setup and previews.

## Included bits

### 3-finger layer swipe

Swipe right with three fingers on a trackpad to move the front window layer to the back. Swipe left to bring the previous layer back to the front.

- **Layer grouping.** Non-overlapping side-by-side windows share one layer and move together. Windows behind them form deeper layers.
- **Continuous loop.** Swiping right steps forward through the window stack and swiping left pulls the previous layer back in either direction.
- **Live transition.** MacBits pre-warms `ScreenCaptureKit` snapshots on three-finger touch down and renders a 120 fps CoreAnimation transition below the Dock and menu bar.

### Mouse gestures

Map extra mouse buttons, including middle click and side buttons, to click actions and hold-and-drag gestures.

- **Trackpad gestures from a mouse.** Hold an extra mouse button and drag to trigger native 4-finger Spaces, Mission Control, and App Exposé gestures, or scrub through window layers.
- **Per-button configuration.** Click any button badge in the MacBits window to detect a hardware button from your mouse, or use Detect Button to add another binding.

### Smooth scrolling

Turns discrete mouse wheel notches into continuous 120 fps scrolling with trackpad-style momentum and native macOS elastic overscroll.

- **Trackpad-safe.** Native trackpad, Magic Mouse, and Command/Control zoom scrolls pass through untouched.
- **Tunable feel.** Adjust scroll speed, smoothness, wheel direction, and Shift + wheel horizontal scrolling inside the MacBits window.

### Quit & Delete

MacBits watches for Finder's "can't be moved to the Trash because it's open" alert and places a floating Quit & Delete button below it. One click quits the running app, dismisses the alert, and moves the app bundle to Trash.

## Permissions

Grant Accessibility and Screen Recording inside the MacBits window. Accessibility is required for all three bits, and Screen Recording is required for live swipe animations. Once granted, the setup banner hides.

When `app/build_app.sh` signs ad-hoc because no local code-signing identity is available, macOS ties privacy grants to the binary hash. After rebuilding, you may need to remove and re-add MacBits in Accessibility and Screen Recording settings, or pass `MACBITS_SIGN_IDENTITY="Your Cert Name"`.

## Requirements

- macOS 14 Sonoma or later.
- Apple Silicon or Intel Mac. Releases include a Universal binary, and source builds compile for the host architecture. Windows and Linux are not supported.

## Install

### One-line install

```bash
curl -fsSL https://raw.githubusercontent.com/fxsh-ai/MacBits/main/install.sh | bash
open ~/Applications/MacBits.app
```

This script downloads the latest GitHub Release zip to `~/Applications/MacBits.app`, or builds from source if no release is published, and clears the macOS download quarantine attribute.

### Manual download from GitHub Releases

1. Download `MacBits-macos.zip` from the Releases page and unzip it.
2. Drag `MacBits.app` into `/Applications` or `~/Applications`.
3. Because MacBits is not Apple-notarized, macOS Gatekeeper blocks the first launch. Run `xattr -cr ~/Applications/MacBits.app` in Terminal, or open the app once, click Done, and click Open Anyway in Privacy & Security inside System Settings.

### Build from source

Building from source requires Xcode Command Line Tools, installed with `xcode-select --install`.

```bash
git clone https://github.com/fxsh-ai/MacBits.git
cd MacBits
./app/build_app.sh --install
open ~/Applications/MacBits.app
```

To package a Universal release zip at `build/MacBits-macos.zip`:

```bash
./app/build_app.sh --universal --release
```

## Tests

```bash
./tests/run_tests.sh
```
