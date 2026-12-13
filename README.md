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

## Build and install

```bash
./app/build_app.sh --install
open ~/Applications/MacBits.app
```

## Tests

```bash
./tests/run_tests.sh
```
