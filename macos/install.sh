#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == "Darwin" ]] || { echo "Сборку приложения выполните на Mac."; exit 1; }
xcrun --find swiftc >/dev/null
# --build путь.app — только собрать туда: не ставить, не запускать, не трогать браузеры (автосборка, проверка).
only=""
if [[ "${1:-}" == --build ]]; then only="${2:?Укажите путь: --build путь/Мостик.app}"; fi
export MACOSX_DEPLOYMENT_TARGET=12.0
host="macos/mostik-host-arm64"
if [[ "$(uname -m)" != arm64 || ! -x "$host" ]]; then
    command -v cargo >/dev/null || { echo "Для сборки из исходников требуется Rust с Cargo"; exit 1; }
    cargo build --locked --release -p mostik-core --bin mostik-host --features dav
    host=target/release/mostik-host
fi
# В /Applications (администратору пароль не нужен): только там программу видно в списках «Конфиденциальность
# и безопасность» — «Универсальный доступ», «Запись экрана», «Полный доступ к диску». Нет права — в ~/Applications.
old="$HOME/Applications/Мостик.app"
if [[ -n "$only" ]]; then app="$only"; elif [[ -w /Applications ]]; then app="/Applications/Мостик.app"; else app="$old"; fi
mkdir -p "$app/Contents/MacOS"
xcrun swiftc -swift-version 5 -O -target "$(uname -m)-apple-macos$MACOSX_DEPLOYMENT_TARGET" -framework AppKit -framework SwiftUI -framework UserNotifications -framework NetFS -framework QuickLookThumbnailing -framework QuickLook \
  -framework VideoToolbox -framework CoreMedia -framework CoreAudio -framework AVFoundation -framework ServiceManagement -framework Carbon -framework IOKit -framework PDFKit -framework MediaPlayer -Xlinker -weak_framework -Xlinker ScreenCaptureKit -import-objc-header macos/VirtualDisplay.h \
    macos/main.swift macos/Model.swift macos/Design.swift macos/Views.swift macos/Screen.swift macos/Desk.swift macos/Edge.swift macos/Audio.swift macos/Browser.swift macos/Continue.swift macos/Quick.swift macos/QuickPanel.swift macos/Automation.swift macos/Lock.swift macos/Phone.swift macos/Focus.swift macos/PhoneScreen.swift macos/PhoneLock.swift macos/PhoneRecord.swift macos/EdgeHost.swift macos/Diagnostics.swift -o "$app/Contents/MacOS/Mostik"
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
# Мост браузерного расширения: его запускает браузер, он передаёт запросы запущенному «Мостику».
xcrun swiftc -swift-version 5 -O -target "$(uname -m)-apple-macos$MACOSX_DEPLOYMENT_TARGET" -framework AppKit macos/native.swift -o "$app/Contents/MacOS/mostik-native"
install -m644 macos/Info.plist "$app/Contents/Info.plist"
# Из какого кода собрано — видно в «Диагностике».
commit="$(git rev-parse --short HEAD 2>/dev/null || true)"
if [[ -n "$commit" && -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]]; then commit+=" + правки"; fi
if [[ -n "$commit" ]]; then plutil -replace MostikCommit -string "$commit" "$app/Contents/Info.plist"; fi
install -m644 macos/Mostik.sdef "$app/Contents/Resources/Mostik.sdef"
plutil -lint "$app/Contents/Info.plist"
# Подпись: локальный сертификат (./macos/make-signing-cert.sh) — тогда разрешения macOS переживают пересборки;
# без него — ad-hoc, и разрешения придётся выдавать заново после каждой сборки.
sign="-"
cert="$(security find-certificate -c "Мостик — локальная подпись" -Z "$HOME/Library/Keychains/login.keychain-db" 2>/dev/null | awk '/SHA-1 hash:/ {print $3; exit}' || true)"
if [[ -n "$cert" ]]; then sign="$cert"; else echo "Подпись ad-hoc: чтобы разрешения не слетали после пересборки, один раз запустите ./macos/make-signing-cert.sh"; fi
codesign --force --sign "$sign" "$app/Contents/MacOS/mostik-host"
codesign --force --sign "$sign" "$app/Contents/MacOS/mostik-native"
codesign --force --sign "$sign" "$app"
codesign --verify --deep "$app"
if [[ -n "$only" ]]; then echo "Собрано: $app"; exit 0; fi
# Расширение: папка для «Загрузить распакованное» и манифесты моста для найденных браузеров (как install.sh в Linux).
ext_id=$(tr -d '[:space:]' < browser-extension/EXTENSION_ID)
share="$HOME/Library/Application Support/Mostik/browser-extension"
mkdir -p "$share" && cp browser-extension/*.{json,js,html,png} "$share/"
native="$app/Contents/MacOS/mostik-native"
for dir in "Google/Chrome" "Google/Chrome Beta" "Chromium" "BraveSoftware/Brave-Browser" "Microsoft Edge" "Vivaldi" "Yandex/YandexBrowser" "Arc/User Data"; do
    base="$HOME/Library/Application Support/$dir"
    [[ -d "$base" ]] || continue
    mkdir -p "$base/NativeMessagingHosts"
    printf '{"name":"dev.mostik","description":"Мостик","path":"%s","type":"stdio","allowed_origins":["chrome-extension://%s/"]}\n' \
        "$native" "$ext_id" > "$base/NativeMessagingHosts/dev.mostik.json"
done
# Firefox ищет мосты здесь, даже если сам эту папку не создал.
mkdir -p "$HOME/Library/Application Support/Mozilla/NativeMessagingHosts"
printf '{"name":"dev.mostik","description":"Мостик","path":"%s","type":"stdio","allowed_extensions":["mostik@mostik.dev"]}\n' \
    "$native" > "$HOME/Library/Application Support/Mozilla/NativeMessagingHosts/dev.mostik.json"
# Новые пункты «Служб» (отправка, скан в папку, вставка скана) — сразу, без перезагрузки.
/System/Library/CoreServices/pbs -update 2>/dev/null || true
# Старая копия в ~/Applications путала бы macOS (две программы с одним идентификатором): закрыть и убрать.
if [[ "$app" != "$old" && -d "$old" ]]; then
    pkill -f "$old/Contents/MacOS/" 2>/dev/null || true
    sleep 1
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$old" 2>/dev/null || true
    rm -rf "$old"
    echo "Старая копия ~/Applications/Мостик.app убрана: «Мостик» теперь в /Applications."
fi
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app" 2>/dev/null || true
open "$app"
