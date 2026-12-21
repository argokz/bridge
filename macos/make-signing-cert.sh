#!/bin/bash
# Локальный сертификат подписи кода для «Мостика» (без платного аккаунта Apple).
# macOS запоминает разрешения («Универсальный доступ», «Запись экрана», «Полный доступ к диску») по подписи:
# с этим сертификатом они переживают пересборки. Сертификат самоподписанный, действует только на этом Mac,
# лежит в связке ключей «Вход»; доступ к его ключу — только у codesign. Запускается один раз.
set -euo pipefail
name="Мостик — локальная подпись"
kc="$HOME/Library/Keychains/login.keychain-db"
if security find-certificate -c "$name" "$kc" >/dev/null 2>&1; then
    echo "Сертификат «$name» уже есть"
    exit 0
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/cfg" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
utf8 = yes
string_mask = utf8only
[dn]
CN = $name
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/cfg" -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
# Пароль нужен только на время импорта.
pass="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -name "$name" -passout "pass:$pass" -out "$tmp/id.p12"
security import "$tmp/id.p12" -k "$kc" -P "$pass" -T /usr/bin/codesign >/dev/null
echo "Сертификат «$name» создан в связке ключей «Вход»"
