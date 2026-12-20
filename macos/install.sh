#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == "Darwin" ]] || { echo "Сборку приложения выполните на Mac."; exit 1; }
xcrun --find swiftc >/dev/null
export MACOSX_DEPLOYMENT_TARGET=12.0
host="macos/mostik-host-arm64"
if [[ "$(uname -m)" != arm64 || ! -x "$host" ]]; then
    command -v cargo >/dev/null || { echo "Для сборки из исходников требуется Rust с Cargo"; exit 1; }
    cargo build --locked --release -p mostik-core --bin mostik-host
    host=target/release/mostik-host
fi
app="$HOME/Applications/Мостик.app"
mkdir -p "$app/Contents/MacOS"
xcrun swiftc -swift-version 5 -O -target "$(uname -m)-apple-macos$MACOSX_DEPLOYMENT_TARGET" -framework AppKit -framework UserNotifications macos/main.swift -o "$app/Contents/MacOS/Mostik"
install -m755 "$host" "$app/Contents/MacOS/mostik-host"
install -m644 macos/Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app/Contents/MacOS/mostik-host"
codesign --force --sign - "$app"
codesign --verify --deep "$app"
open "$app"
