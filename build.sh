#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
if (( ${sdk_version%%.*} < 26 )); then
  echo "Xcode 26 or a newer iOS SDK is required." >&2
  exit 1
fi
target=arm64-apple-ios17.0
for unit in YTFrameStep Shelf; do
  xcrun clang -target "$target" -isysroot "$sdk" -fobjc-arc -fblocks -O2 -c "$unit.m" -o "$unit.o"
done
xcrun swiftc -target "$target" -sdk "$sdk" -emit-library -parse-as-library -O -module-name YTTimeLibrary Library.swift GlassGlyphs.swift GlassPanel.swift EdgePanelSymbols.swift EdgePluginPanel.swift ClipSwipeMask.swift Shelf.o YTFrameStep.o -framework UIKit -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework Vision -framework QuartzCore -framework CoreGraphics -framework IOSurface -framework CoreImage -framework VideoToolbox -framework ImageIO -Xlinker -install_name -Xlinker @rpath/YTFrameStep.dylib -o YTFrameStep.dylib
codesign --force --sign - YTFrameStep.dylib
codesign --verify YTFrameStep.dylib
