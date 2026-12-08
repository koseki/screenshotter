#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP="ScreenShotter.app"
MACOS="$APP/Contents/MacOS"

echo "==> Cleaning"
rm -rf "$APP"
mkdir -p "$MACOS"
mkdir -p "$APP/Contents/Resources"

echo "==> Compiling"
swiftc -O src/main.swift -o "$MACOS/ScreenShotter" -framework Cocoa

echo "==> Installing Info.plist"
cp Info.plist "$APP/Contents/Info.plist"

SIGN_ID="ScreenShotter Dev"
if security find-identity -p codesigning | grep -q "$SIGN_ID"; then
    echo "==> Code signing with '$SIGN_ID' (stable identity → 権限は再許可不要)"
    codesign --force --deep --sign "$SIGN_ID" "$APP"
else
    echo "==> '$SIGN_ID' が無いためアドホック署名 (再ビルドで権限が切れる場合あり)"
    codesign --force --deep --sign - "$APP"
fi

echo "==> Done: $(pwd)/$APP"
