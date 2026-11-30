#!/usr/bin/env bash
set -euo pipefail

SRC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="${1:-$SRC_DIR/dist/DS5Bar.app}"

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
rm -f "$APP_DIR/Icon"$'\r'
xattr -cr "$APP_DIR"

swiftc -O -swift-version 5 \
  -framework Cocoa \
  -framework SwiftUI \
  -framework GameController \
  -framework IOKit \
  -framework IOBluetooth \
  "$SRC_DIR/main.swift" \
  "$SRC_DIR/HardwareTester.swift" \
  -o "$APP_DIR/Contents/MacOS/DS5Bar"

cp "$SRC_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"
rm -f "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$SRC_DIR/assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIconV2.icns"
cp "$SRC_DIR/assets/AppIcon-Light.png" "$APP_DIR/Contents/Resources/AppIcon-Light.png"
cp "$SRC_DIR/assets/AppIcon-Dark.png" "$APP_DIR/Contents/Resources/AppIcon-Dark.png"
xattr -cr "$APP_DIR"

codesign --force --deep --sign - "$APP_DIR"
touch "$APP_DIR"
echo "Built and signed: $APP_DIR"
