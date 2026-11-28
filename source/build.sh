#!/bin/bash
set -euo pipefail
source_dir="$(cd "$(dirname "$0")" && pwd)"
app="${1:-$(dirname "$source_dir")/Timebox Desk.app}"
mkdir -p "$app/Contents/MacOS"
cp "$source_dir/Info.plist" "$app/Contents/Info.plist"
xcrun swiftc -target arm64-apple-macosx13.0 -O "$source_dir"/*.swift \
    -lsqlite3 -o "$app/Contents/MacOS/TimeboxDesk"
codesign --force --sign - "$app"
