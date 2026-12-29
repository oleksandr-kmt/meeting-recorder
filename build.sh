#!/bin/bash
# Збирає MeetingRecorder.app (потрібні лише Command Line Tools, Xcode не обов'язковий).
#
#   ./build.sh              — зібрати build/MeetingRecorder.app для поточної архітектури
#   ./build.sh install      — зібрати та встановити в /Applications
#   UNIVERSAL=1 ./build.sh  — універсальний бінарник (Apple Silicon + Intel)
#   CODESIGN_IDENTITY="Назва сертифіката" ./build.sh — підпис іншим сертифікатом («-» — ad-hoc)
#
# За замовчуванням підписує сертифікатом «MeetingRecorder Local Signing» (створює
# tools/make-signing-cert.sh): підпис сталий, тож дозволи macOS не злітають після перезбірки.
# Якщо сертифіката немає — ad-hoc підпис і попередження.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="MeetingRecorder"
APP="build/${APP_NAME}.app"
LOCAL_CERT="MeetingRecorder Local Signing"
if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    IDENTITY="$CODESIGN_IDENTITY"
else
    # SHA-1 сертифіката: за назвою codesign не знаходить самопідписаний (недовірений) сертифікат
    IDENTITY=$(security find-identity -p codesigning 2>/dev/null \
        | awk -v n="\"$LOCAL_CERT\"" 'index($0, n) { print $2; exit }')
    if [[ -z "$IDENTITY" ]]; then
        IDENTITY="-"
        echo "⚠️  Сертифіката «$LOCAL_CERT» немає — ad-hoc підпис, дозволи злетять після встановлення."
        echo "    Створіть його один раз: tools/make-signing-cert.sh"
    fi
fi

if [[ "${UNIVERSAL:-0}" == "1" ]]; then
    BINARIES=()
    for arch in arm64 x86_64; do
        swift build -c release --triple "${arch}-apple-macosx14.0"
        BINARIES+=(".build/${arch}-apple-macosx/release/${APP_NAME}")
    done
else
    swift build -c release
    BINARIES=("$(swift build -c release --show-bin-path)/${APP_NAME}")
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
if [[ ${#BINARIES[@]} -gt 1 ]]; then
    lipo -create "${BINARIES[@]}" -output "$APP/Contents/MacOS/${APP_NAME}"
else
    cp "${BINARIES[0]}" "$APP/Contents/MacOS/${APP_NAME}"
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Ресурсні бандли залежностей (WhisperKit → swift-transformers). SwiftPM шукає їх у корені .app
# або за абсолютним шляхом у .build, тож копія в Resources — запас на випадок перенесення збірки.
for bundle in "$(dirname "${BINARIES[0]}")"/*.bundle; do
    [[ -d "$bundle" ]] && cp -R "$bundle" "$APP/Contents/Resources/"
done
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

codesign --force --options runtime \
    --entitlements Resources/MeetingRecorder.entitlements \
    --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
echo "Зібрано: $APP ($(lipo -archs "$APP/Contents/MacOS/${APP_NAME}"))"

if [[ "${1:-}" == "install" ]]; then
    pkill -x "$APP_NAME" 2>/dev/null || true
    rm -rf "/Applications/${APP_NAME}.app"
    cp -R "$APP" "/Applications/${APP_NAME}.app"
    echo "Встановлено: /Applications/${APP_NAME}.app"
fi
