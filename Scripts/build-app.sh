#!/bin/bash
# Builds dist/HomePodTune.app. Signs with a stable identity so macOS keeps the
# Microphone / System Audio Recording grants across rebuilds.
set -euo pipefail
cd "$(dirname "$0")/.."
# Uses SIGN_IDENTITY if set, otherwise the first "Apple Development" certificate in the
# keychain, otherwise an ad-hoc signature (macOS then asks for permissions again after
# every rebuild).
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development[^"]*\)".*/\1/p' | head -1)}"
IDENTITY="${IDENTITY:--}"
APP=dist/HomePodTune.app

swift build -c release
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/HomePodTune "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
printf 'APPL????' > "$APP/Contents/PkgInfo"
codesign --force --sign "$IDENTITY" --identifier "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" Resources/Info.plist)" "$APP"
codesign -dvv "$APP" 2>&1 | grep -E "Authority|Signature" | head -2
