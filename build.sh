#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
output="$project/build"
app="$output/SwiftCopy.app"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$output/module-cache"

cp "$project/Sources/Info.plist" "$app/Contents/Info.plist"
xcrun swift -module-cache-path "$output/module-cache" "$project/Tools/make-icon.swift" "$output/SwiftCopy.iconset"
python3 "$project/Tools/pack-icon.py" "$output/SwiftCopy.iconset" "$app/Contents/Resources/SwiftCopy.icns"

for architecture in x86_64 arm64; do
    xcrun swiftc -O -sdk "$sdk" -target "$architecture-apple-macos13.0" \
        -module-cache-path "$output/module-cache" -o "$output/SwiftCopy-$architecture" "$project/Sources/"*.swift
done

xcrun lipo -create "$output/SwiftCopy-x86_64" "$output/SwiftCopy-arm64" -output "$app/Contents/MacOS/SwiftCopy"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --verbose=2 "$app"
plutil -lint "$app/Contents/Info.plist"

version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")"
ditto -c -k --sequesterRsrc --keepParent "$app" "$output/SwiftCopy-$version-macOS.zip"
