#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

scratch="$PWD/.build/holdpad"
xcrun swift build -c release --scratch-path "$scratch" --product HoldPadApp >&2
binary_dir=$(xcrun swift build -c release --scratch-path "$scratch" --show-bin-path)
app="$scratch/HoldPad.app"
imports=$(xcrun nm -u "$binary_dir/HoldPadApp")
if printf '%s\n' "$imports" | grep -Eq 'CGAssociateMouseAndMouseCursorPosition|CGWarpMouseCursorPosition|CGDisplayMoveCursorToPoint|CGDisplayHideCursor|CGDisplayShowCursor|CGEventPostToPid|CGEventCreateKeyboardEvent|CGEventCreateMouseEvent|IOHIDPostEvent'; then
    printf '%s\n' 'Refusing to package: HoldPad imports cursor control or a non-media event injection API.' >&2
    exit 1
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$scratch/HoldPad.iconset"
cp "$binary_dir/HoldPadApp" "$app/Contents/MacOS/HoldPad"
cp LICENSE THIRD_PARTY_NOTICES.md "$app/Contents/Resources/"

xcrun swift Assets/DrawHoldPadIcon.swift "$scratch/HoldPad-1024.png"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -z "$size" "$size" "$scratch/HoldPad-1024.png" --out "$scratch/HoldPad.iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$double" "$double" "$scratch/HoldPad-1024.png" --out "$scratch/HoldPad.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$scratch/HoldPad.iconset" -o "$app/Contents/Resources/HoldPad.icns"

cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>HoldPad</string>
    <key>CFBundleIdentifier</key><string>org.holdpad.app</string>
    <key>CFBundleName</key><string>HoldPad</string>
    <key>CFBundleDisplayName</key><string>HoldPad</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.2.0</string>
    <key>CFBundleVersion</key><string>3</string>
    <key>HoldPadReleaseVersion</key><string>0.2.0</string>
    <key>CFBundleIconFile</key><string>HoldPad</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
</dict></plist>
EOF
plutil -lint "$app/Contents/Info.plist" >&2
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
