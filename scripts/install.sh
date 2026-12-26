#!/bin/sh
# Installs the Release build into ~/Applications and relaunches Nib: quit (sessions recorded, no questions asked),
# replace the bundle, re-register it with Launch Services, open. With --build, builds first.
# Usage: sh scripts/install.sh [--build]
set -e
cd "$(dirname "$0")/.."
APP="$PWD/.build/DerivedData/Build/Products/Release/Nib.app"
TARGET="$HOME/Applications/Nib.app"
ID=com.chengffei.nib
LS=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

if [ "$1" = "--build" ]; then
  export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
  xcodegen generate >/dev/null
  xcodebuild -project Nib.xcodeproj -scheme Nib -configuration Release -derivedDataPath .build/DerivedData build 2>&1 | grep -E "error:|BUILD" || true
fi
[ -d "$APP" ] || { echo "no build at $APP"; exit 1; }

# Sign with the Apple Development identity when this Mac has one. An ad-hoc signature changes with every build,
# so macOS forgets privacy grants such as Accessibility after each install; a team signature keeps them.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')
if [ -n "$IDENTITY" ]; then
  ENT=$(mktemp)
  printf '%s' '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><false/><key>com.apple.security.device.audio-input</key><true/></dict></plist>' > "$ENT"
  codesign --force --options runtime --entitlements "$ENT" --sign "$IDENTITY" "$APP"
  rm -f "$ENT"
fi

# The running Nib quits without asking about running programs: it records their sessions for Resume all instead.
if ps -axo comm | grep -q "[M]acOS/Nib$"; then
  MARK="$HOME/Library/Application Support/Nib/quit-for-reinstall"
  mkdir -p "$(dirname "$MARK")" && touch "$MARK"
  osascript -e "tell application id \"$ID\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do
    ps -axo comm | grep -q "[M]acOS/Nib$" || break
    sleep 0.5
  done
  if ps -axo comm | grep -q "[M]acOS/Nib$"; then echo "Nib did not quit"; rm -f "$MARK"; exit 1; fi
fi

rm -rf "$TARGET"
ditto "$APP" "$TARGET"
"$LS" -u "$APP" >/dev/null 2>&1 || true
"$LS" -f "$TARGET" >/dev/null 2>&1 || true
open -a "$TARGET"
echo "installed $(defaults read "$TARGET/Contents/Info.plist" CFBundleShortVersionString) from $(stat -f %Sm -t '%H:%M' "$APP/Contents/MacOS/Nib")"
