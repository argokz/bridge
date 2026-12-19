#!/bin/bash
# Установка для текущего пользователя, без sudo.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -s) == Darwin ]]; then exec ./macos/install.sh; fi
for cmd in cargo systemctl zenity; do command -v "$cmd" >/dev/null || { echo "Отсутствует $cmd" >&2; exit 1; }; done
/usr/bin/python3 -c "import gi; gi.require_version('Gtk','3.0'); from gi.repository import Gtk, Gio" || {
  echo 'Нужны python3-gi и gir1.2-gtk-3.0' >&2; exit 1;
}
cargo build --locked --release -q -p mostikd
BIN="$HOME/.local/bin"
mkdir -p "$BIN" "$HOME/.config/systemd/user" "$HOME/.local/share/applications"
install -m755 target/release/mostikd "$BIN/mostikd.new"
mv "$BIN/mostikd.new" "$BIN/mostikd"
install -m755 linux/mostik "$BIN/mostik"
install -m755 linux/mostik-edges "$BIN/mostik-edges"
install -m755 linux/mostik-app "$BIN/mostik-app"

# Браузерное расширение: мост native messaging + манифесты для Chrome/Chromium/Firefox.
install -m755 linux/mostik-native "$BIN/mostik-native"
EXT_ID=$(tr -d '[:space:]' < browser-extension/EXTENSION_ID)
SHARE="$HOME/.local/share/mostik/browser-extension"
mkdir -p "$SHARE" && cp browser-extension/*.{json,js,html,png} "$SHARE/"
for dir in "$HOME/.config/google-chrome" "$HOME/.config/chromium" "$HOME/.config/BraveSoftware/Brave-Browser" "$HOME/.config/yandex-browser"; do
  [ -d "$dir" ] || continue
  mkdir -p "$dir/NativeMessagingHosts"
  cat > "$dir/NativeMessagingHosts/dev.mostik.json" <<JSON
{"name":"dev.mostik","description":"Мостик","path":"$BIN/mostik-native","type":"stdio","allowed_origins":["chrome-extension://$EXT_ID/"]}
JSON
done
mkdir -p "$HOME/.mozilla/native-messaging-hosts"
cat > "$HOME/.mozilla/native-messaging-hosts/dev.mostik.json" <<JSON
{"name":"dev.mostik","description":"Мостик","path":"$BIN/mostik-native","type":"stdio","allowed_extensions":["mostik@mostik.dev"]}
JSON
cat > "$HOME/.config/systemd/user/mostikd.service" <<'UNIT'
[Unit]
Description=Мостик — обмен между устройствами
After=graphical-session.target
PartOf=graphical-session.target

[Service]
ExecStart=%h/.local/bin/mostikd
Restart=on-failure
RestartSec=3
Nice=5
UMask=0077

[Install]
WantedBy=graphical-session.target
UNIT
cat > "$HOME/.local/share/applications/dev.mostik.desktop" <<DESKTOP
[Desktop Entry]
Name=Мостик
Comment=Отправить файлы на другое устройство
Type=Application
Exec="$BIN/mostik" -- %F
Icon=folder-remote
Terminal=false
Categories=Network;FileTransfer;
MimeType=application/octet-stream;text/plain;image/jpeg;image/png;application/pdf;video/mp4;application/zip;
DESKTOP
if command -v update-desktop-database >/dev/null; then update-desktop-database "$HOME/.local/share/applications"; fi
SCR="$HOME/.local/share/nautilus/scripts"
mkdir -p "$SCR"
cat > "$SCR/Мостик — отправить" <<'SCRIPT'
#!/bin/bash
if (( $# )); then exec "$HOME/.local/bin/mostik" -- "$@"; fi
mapfile -t files < <(printf '%s' "$NAUTILUS_SCRIPT_SELECTED_FILE_PATHS")
exec "$HOME/.local/bin/mostik" -- "${files[@]}"
SCRIPT
chmod +x "$SCR/Мостик — отправить"
if [[ -f "$SCR/Отправить на телефон" ]] && grep -q 'dev.mostik.Daemon1.SendFiles' "$SCR/Отправить на телефон"; then
  mkdir -p "$HOME/.local/share/mostik"
  mv -n "$SCR/Отправить на телефон" "$HOME/.local/share/mostik/nautilus-0.2.bak"
fi
EXT="$HOME/.local/share/gnome-shell/extensions/mostik@mostik.dev"
mkdir -p "$EXT"
cp gnome-extension/mostik@mostik.dev/* "$EXT/"
if command -v gnome-extensions >/dev/null; then
  gnome-extensions enable mostik@mostik.dev 2>/dev/null || /usr/bin/python3 - <<'PY'
from gi.repository import Gio
s=Gio.Settings.new('org.gnome.shell')
items=s.get_strv('enabled-extensions')
if 'mostik@mostik.dev' not in items:
    s.set_strv('enabled-extensions',items+['mostik@mostik.dev'])
    Gio.Settings.sync()
PY
fi
systemctl --user daemon-reload
systemctl --user enable mostikd.service
systemctl --user restart mostikd.service
for attempt in {1..25}; do
  if gdbus call --session -d dev.mostik.Daemon -o /dev/mostik/Daemon -m dev.mostik.Daemon1.GetState >/dev/null 2>&1; then break; fi
  sleep 0.2
done
gdbus call --session -d dev.mostik.Daemon -o /dev/mostik/Daemon -m dev.mostik.Daemon1.GetState >/dev/null
echo "Готово. Откройте «Мостик» через меню приложений. Для обновления панели GNOME может понадобиться повторный вход."
