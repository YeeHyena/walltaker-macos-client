#!/bin/bash
# Builds build/Walltaker.app (needs Xcode or the Command Line Tools).
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
BIN="$(swift build -c release --show-bin-path)"
APP="build/Walltaker.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN/Walltaker" "$APP/Contents/MacOS/Walltaker"
cp Info.plist "$APP/Contents/Info.plist"

# Optional custom menu bar icon: MenuIcon.png / MenuIcon@2x.png (or .pdf) next to this script.
mkdir -p "$APP/Contents/Resources"
for f in MenuIcon*; do
    if [ -f "$f" ]; then cp "$f" "$APP/Contents/Resources/"; echo "Bundled $f"; fi
done

# App icon: built from the same MenuIcon image (prefers the @2x file, which is usually larger).
ICON_SRC=""
if [ -f "MenuIcon@2x.png" ]; then ICON_SRC="MenuIcon@2x.png"
elif [ -f "MenuIcon.png" ]; then ICON_SRC="MenuIcon.png"; fi

if [ -n "$ICON_SRC" ]; then
    SET="build/AppIcon.iconset"
    rm -rf "$SET"; mkdir -p "$SET"
    for size in 16 32 128 256 512; do
        sips -z "$size" "$size" "$ICON_SRC" --out "$SET/icon_${size}x${size}.png" >/dev/null
        sips -z "$((size * 2))" "$((size * 2))" "$ICON_SRC" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$SET" -o "$APP/Contents/Resources/AppIcon.icns"
    rm -rf "$SET"
    echo "Built app icon from $ICON_SRC"
fi

codesign --force --sign - "$APP"
echo "Built $APP"
echo "Run it with: open $APP"
