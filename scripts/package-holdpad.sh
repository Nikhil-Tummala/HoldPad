#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

app=$(sh scripts/build-holdpad.sh)
version=$(/usr/libexec/PlistBuddy -c 'Print HoldPadReleaseVersion' "$app/Contents/Info.plist")
arch=$(xcrun lipo -archs "$app/Contents/MacOS/HoldPad" | tr ' ' '-')
release="$PWD/.build/holdpad-release"
mkdir -p "$release"
staging=$(mktemp -d "$release/staging.XXXXXX")
trap 'rm -rf "$staging"' EXIT
trap 'exit 1' HUP INT TERM
name="HoldPad-$version-macos-$arch"
mkdir "$staging/$name"
ditto "$app" "$staging/$name/HoldPad.app"
cp LICENSE THIRD_PARTY_NOTICES.md "$staging/$name/"
cp docs/INSTALLATION.md "$staging/$name/INSTALL.md"
cp docs/TROUBLESHOOTING.md "$staging/$name/"
ditto -c -k --sequesterRsrc --keepParent "$staging/$name" "$staging/$name.zip"

# Verify the copy users receive, not merely the bundle in the build directory.
mkdir "$staging/verify"
ditto -x -k "$staging/$name.zip" "$staging/verify"
codesign --verify --strict "$staging/verify/$name/HoldPad.app"
(cd "$staging" && shasum -a 256 "$name.zip" > "$name.zip.sha256")
mv "$staging/$name.zip" "$staging/$name.zip.sha256" "$release/"
printf '%s\n' "$release/$name.zip" "$release/$name.zip.sha256"
