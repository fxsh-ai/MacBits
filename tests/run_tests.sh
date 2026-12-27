#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
mkdir -p "$BUILD_DIR"

SDK_FLAGS=()
if [[ ! -d "/Applications/Xcode.app" && -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
  SDK_FLAGS=(-sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk)
elif [[ ! -d "/Applications/Xcode.app" && -d "/Library/Developer/CommandLineTools/SDKs/MacOSX15.2.sdk" ]]; then
  SDK_FLAGS=(-sdk /Library/Developer/CommandLineTools/SDKs/MacOSX15.2.sdk)
fi

TEST_BIN="$BUILD_DIR/MacBitsTests"

swiftc \
  -parse-as-library \
  "${SDK_FLAGS[@]}" \
  -target arm64-apple-macosx14.0 \
  -framework SwiftUI \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework QuartzCore \
  -framework ScreenCaptureKit \
  "$ROOT_DIR/app/WindowLayers.swift" \
  "$ROOT_DIR/app/WindowRaiser.swift" \
  "$ROOT_DIR/app/MultitouchTracker.swift" \
  "$ROOT_DIR/app/LayerSwipeAnimator.swift" \
  "$ROOT_DIR/app/LayerSwipeTweak.swift" \
  "$ROOT_DIR/app/MouseGestureConfig.swift" \
  "$ROOT_DIR/app/DockSwipeSynthesizer.swift" \
  "$ROOT_DIR/app/MouseGestureTweak.swift" \
  "$ROOT_DIR/app/SmoothScrollConfig.swift" \
  "$ROOT_DIR/app/SmoothScrollTweak.swift" \
  "$ROOT_DIR/app/QuitAndDeleteTweak.swift" \
  "$ROOT_DIR/tests/MacBitsTests.swift" \
  -o "$TEST_BIN"

"$TEST_BIN"
