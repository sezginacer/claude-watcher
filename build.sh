#!/bin/bash
# Builds a universal "Claude Watcher.app" and a distributable zip in dist/.
set -euo pipefail
cd "$(dirname "$0")"

APP="dist/Claude Watcher.app"
# Version comes from $VERSION (CI sets it from the tag), else the latest git tag, so local builds match releases.
VERSION="${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')}"
VERSION="${VERSION:-0.0.0}"
rm -rf build dist
mkdir -p build "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Universal binary (Apple Silicon + Intel), macOS 13+ for MenuBarExtra.
for arch in arm64 x86_64; do
  swiftc -O -parse-as-library -target "$arch-apple-macos13.0" ClaudeWatcher.swift -o "build/ClaudeWatcher-$arch"
done
lipo -create build/ClaudeWatcher-arm64 build/ClaudeWatcher-x86_64 -output "$APP/Contents/MacOS/ClaudeWatcher"

# App icon
swift scripts/make-icon.swift build/icon.png
mkdir -p build/AppIcon.iconset
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out "build/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon.png --out "build/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

cp Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
# Ad-hoc signature: runs locally; not notarized (needs a paid Apple Developer ID).
codesign --force --deep --sign - "$APP"

ditto -c -k --keepParent "$APP" "dist/ClaudeWatcher-$VERSION.zip"
echo "Built $APP and dist/ClaudeWatcher-$VERSION.zip"
