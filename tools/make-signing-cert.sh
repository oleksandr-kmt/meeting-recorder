#!/bin/bash
# Створює самопідписаний сертифікат «MeetingRecorder Local Signing» у зв'язці ключів login.
# Потрібен один раз на Mac: build.sh підписує ним програму, і дозволи macOS (мікрофон,
# запис екрана) переживають перезбірки. Див. DOCUMENTATION.md, розділ 8.3.
#
# Увага: новий сертифікат = новий підпис, тож дозволи доведеться видати ще раз (один раз).
# Якщо сертифікат уже є — скрипт нічого не робить.
set -euo pipefail
NAME="MeetingRecorder Local Signing"

if security find-identity -p codesigning | grep -q "\"$NAME\""; then
    echo "Сертифікат «$NAME» уже є:"
    security find-identity -p codesigning | grep "\"$NAME\""
    exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cfg.cnf" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cfg.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASS=$(openssl rand -hex 12)
# -legacy: Security.framework не читає PKCS#12 із сучасним шифруванням OpenSSL 3+
LEGACY=""
openssl pkcs12 -help 2>&1 | grep -q -- "-legacy" && LEGACY="-legacy"
openssl pkcs12 -export $LEGACY -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -name "$NAME" -passout "pass:$PASS" -out "$TMP/id.p12"
security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
    -P "$PASS" -T /usr/bin/codesign
echo "Готово:"
security find-identity -p codesigning | grep "\"$NAME\""
