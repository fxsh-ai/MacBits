# MacBits

MacBits is a native macOS menu bar app for small, toggleable macOS utilities, with an optional visual app window for previews and setup.

## Included bits

### 3-Finger Layer Swipe
Swipe right with three fingers to push the front window layer to the back, or swipe left to pull the previous layer back on top, looping continuously around the stack like a carousel.

- **Layer grouping:** Non-overlapping side-by-side windows share one layer and move together. Windows behind them form deeper layers.
- **Looping carousel:** Swipe right to step forward through the stack and swipe left to pull the previous layer right back, looping smoothly in both directions.
- **Live animation:** Pre-warms `ScreenCaptureKit` snapshots on 3-finger touch down and composites a 120fps CoreAnimation glide-away transition below the Dock and Menu Bar.

### Quit & Delete
Watches for Finder's "can't be moved to the Trash because it's open" alert and shows a floating **Quit & Delete** card directly below it to quit the app, dismiss the alert, and move the bundle to Trash in one click.

## Permissions

Grant **Accessibility** (required) and **Screen Recording** (for live swipe animation) inside the MacBits window. Once granted, the setup banner animates away automatically.

If `build_app.sh` signs ad-hoc (no local code-signing identity), macOS ties TCC grants to the binary hash, so after rebuilding you may need to remove and re-add MacBits in Accessibility / Screen Recording Settings (or pass `MACBITS_SIGN_IDENTITY="Your Cert Name"`).

## Requirements

- macOS 14 (Sonoma) or later.
- Built for Apple Silicon and Intel Macs (Universal binary in releases, native build from source). Windows and Linux are not supported.

## Install

### One-line install (recommended)

```bash
curl -fsSL https://raw.githubusercontent.com/fxsh-ai/MacBits/main/install.sh | bash
open ~/Applications/MacBits.app
```

This downloads the latest GitHub Release zip to `~/Applications/MacBits.app` (or builds from source if no release is published yet) and clears the macOS download quarantine attribute.

### Manual download from GitHub Releases

1. Download `MacBits-macos.zip` from the Releases page and unzip it.
2. Drag `MacBits.app` into `/Applications` or `~/Applications`.
3. Because MacBits is not Apple-notarized, macOS Gatekeeper blocks the first launch. Either run `xattr -cr ~/Applications/MacBits.app` in Terminal, or open the app once, click Done, and click **Open Anyway** in **System Settings > Privacy & Security**.

### Build from source

Requires Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/fxsh-ai/MacBits.git
cd MacBits
./app/build_app.sh --install
open ~/Applications/MacBits.app
```

To package a Universal release zip (`build/MacBits-macos.zip`):

```bash
./app/build_app.sh --universal --release
```

## Tests

```bash
./tests/run_tests.sh
```
