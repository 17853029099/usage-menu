#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="${USAGE_MENU_BUILD_DIR:-.}/用量查看.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
rm -f "$app/Contents/Resources/GeminiUsage.js"
cp Resources/Logos/{ProviderIcon-gemini.svg,ProviderIcon-antigravity.svg,ProviderIcon-codex.svg,LICENSE-CodexBar.txt} "$app/Contents/Resources/"
cp LICENSE "$app/Contents/Resources/"

icon_work=$(mktemp -d "${TMPDIR:-/tmp}/usage-menu-icon.XXXXXX")
trap 'rm -rf "$icon_work"' EXIT
iconset="$icon_work/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    double_size=$((size * 2))
    sips -z "$size" "$size" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$double_size" "$double_size" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"

if [[ "${1:-}" == "--universal" ]]; then
    for arch in arm64 x86_64; do
        xcrun swiftc -swift-version 5 -O -target "$arch-apple-macos13.0" Sources/*.swift -o "$icon_work/UsageMenu-$arch"
    done
    xcrun lipo -create "$icon_work/UsageMenu-arm64" "$icon_work/UsageMenu-x86_64" -output "$app/Contents/MacOS/UsageMenu"
else
    xcrun swiftc -swift-version 5 -O -target "$(uname -m)-apple-macos13.0" Sources/*.swift -o "$app/Contents/MacOS/UsageMenu"
fi
cp Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
