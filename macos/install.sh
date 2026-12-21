#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == "Darwin" ]] || { echo "Сборку приложения выполните на Mac."; exit 1; }
xcrun --find swiftc >/dev/null
export MACOSX_DEPLOYMENT_TARGET=12.0
host="macos/mostik-host-arm64"
if [[ "$(uname -m)" != arm64 || ! -x "$host" ]]; then
    command -v cargo >/dev/null || { echo "Для сборки из исходников требуется Rust с Cargo"; exit 1; }
    cargo build --locked --release -p mostik-core --bin mostik-host --features dav
    host=target/release/mostik-host
fi
app="$HOME/Applications/Мостик.app"
mkdir -p "$app/Contents/MacOS"
xcrun swiftc -swift-version 5 -O -target "$(uname -m)-apple-macos$MACOSX_DEPLOYMENT_TARGET" -framework AppKit -framework SwiftUI -framework UserNotifications -framework NetFS -framework QuickLookThumbnailing \
  -framework VideoToolbox -framework CoreMedia -framework CoreAudio -framework AVFoundation -Xlinker -weak_framework -Xlinker ScreenCaptureKit -import-objc-header macos/VirtualDisplay.h \
    macos/main.swift macos/Model.swift macos/Views.swift macos/Screen.swift macos/Desk.swift macos/Edge.swift macos/Audio.swift -o "$app/Contents/MacOS/Mostik"
icon_tmp="$(mktemp -d)"
trap 'rm -rf "$icon_tmp"' EXIT
xcrun swiftc -swift-version 5 -O -target "$(uname -m)-apple-macos$MACOSX_DEPLOYMENT_TARGET" -framework AppKit macos/icon.swift -o "$icon_tmp/mkicon"
"$icon_tmp/mkicon" "$icon_tmp/icon.png"
mkdir -p "$icon_tmp/AppIcon.iconset" "$app/Contents/Resources"
for s in 16 32 128 256 512; do
    sips -z $s $s "$icon_tmp/icon.png" --out "$icon_tmp/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) "$icon_tmp/icon.png" --out "$icon_tmp/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$icon_tmp/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
install -m755 "$host" "$app/Contents/MacOS/mostik-host"
install -m644 macos/Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app/Contents/MacOS/mostik-host"
codesign --force --sign - "$app"
codesign --verify --deep "$app"
open "$app"
