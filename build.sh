#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
work="$root/work/sidecar-main-2026-11-14"
app="${1:-$root/outputs/Sidecar主屏/MacToPad.app}"
mkdir -p "$work/module-cache" "$app/Contents/MacOS"
xcrun clang -fobjc-arc -O2 -c "$here/Bridge.m" -o "$work/Bridge.o"
xcrun swiftc -O -module-cache-path "$work/module-cache" -import-objc-header "$here/Bridge.h" \
  "$here/main.swift" "$here/ConnectionGuide.swift" "$here/QuickConnect.swift" "$here/ExclusiveDisplay.swift" "$work/Bridge.o" -o "$app/Contents/MacOS/SidecarMain"
cp "$here/Info.plist" "$app/Contents/Info.plist"
iconset="$work/AppIcon.iconset"
mkdir -p "$iconset" "$app/Contents/Resources"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$here/AppIcon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$here/AppIcon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
python3 "$here/pack-icon.py" "$iconset" "$app/Contents/Resources/AppIcon.icns"
cp "$here/WeChatDonation.jpg" "$app/Contents/Resources/WeChatDonation.jpg"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
