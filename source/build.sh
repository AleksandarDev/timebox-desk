#!/bin/bash
set -euo pipefail
source_dir="$(cd "$(dirname "$0")" && pwd)"
app="${1:-$(dirname "$source_dir")/Timebox Desk.app}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$source_dir/Info.plist" "$app/Contents/Info.plist"

icon_source="$(dirname "$source_dir")/branding/TimeboxDesk.png"
icon_dir="$(mktemp -d)"
trap 'rm -r -- "$icon_dir"' EXIT
iconset="$icon_dir/TimeboxDesk.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    retina=$((size * 2))
    sips -z "$size" "$size" "$icon_source" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$retina" "$retina" "$icon_source" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/TimeboxDesk.icns"

xcrun swiftc -target arm64-apple-macosx13.0 -O "$source_dir"/*.swift \
    -lsqlite3 -o "$app/Contents/MacOS/TimeboxDesk"
codesign --force --sign - "$app"
