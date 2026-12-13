# MacBits

MacBits is a native macOS menu bar app for small, toggleable quality-of-life utilities.

## Included utilities

### 3-Finger Layer Swipe
Swipe left or right with three fingers on the trackpad to push the front window layer behind the layer underneath it, bringing the next layer forward.

- **Layer grouping:** Side-by-side windows that do not overlap share a single layer and move together. Windows stacked behind them form deeper layers.
- **Bidirectional browsing:** Swipe in either direction to start peeling layers away, continue in that direction to step deeper, and swipe the opposite way to pull the previous layer back to the front.
- **Live animation:** Uses `ScreenCaptureKit` and CoreAnimation springs for a 120fps peel-and-tuck transition below the Dock and Menu Bar. Falls back to an instant Accessibility switch with a brief HUD when Screen Recording is not granted or Reduce Motion is enabled.

## Permissions

- **Accessibility (required):** Reorders windows across apps.
- **Screen Recording (optional):** Enables the live swipe animation.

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
