#!/bin/bash
# Build Hằng Studio -> dist/Hằng Studio.app + dist/HangStudio.dmg (+ copy ra Desktop)
set -e
cd "$(dirname "$0")/.."
ROOT=$(pwd)
NAME="Hang Studio Local Signing"

# Icon
if [ ! -f Resources/AppIcon.icns ] || [ scripts/make_icon.swift -nt Resources/AppIcon.icns ]; then
  T=$(mktemp -d)
  swiftc scripts/make_icon.swift -o "$T/mkicon"
  "$T/mkicon" "$T/icon.png"
  IS="$T/AppIcon.iconset"; mkdir "$IS"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$T/icon.png" --out "$IS/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$T/icon.png" --out "$IS/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$IS" -o Resources/AppIcon.icns
  rm -rf "$T"
fi

swift build -c release
BIN=$(swift build -c release --show-bin-path)/HangStudio

# Dựng + ký ở thư mục tạm ngoài Desktop (iCloud gắn xattr lên Desktop làm hỏng chữ ký)
WORK=$(mktemp -d)
APP="$WORK/Hằng Studio.app"
rm -rf dist; mkdir -p dist "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/HangStudio"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

xattr -cr "$APP" 2>/dev/null || true
if security find-certificate -c "$NAME" >/dev/null 2>&1; then
  codesign --force --deep -s "$NAME" "$APP"
else
  echo "CẢNH BÁO: thiếu chứng chỉ '$NAME' (chạy scripts/setup_signing.sh) — ký ad-hoc, quyền macOS có thể bị hỏi lại sau mỗi lần build."
  codesign --force --deep -s - "$APP"
fi

codesign --verify --deep --strict "$APP"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Hằng Studio" -srcfolder "$STAGE" -ov -format UDZO dist/HangStudio.dmg >/dev/null
rm -rf "$STAGE"
ditto --noextattr --norsrc "$APP" "dist/Hằng Studio.app"
rm -rf "$WORK"
cp dist/HangStudio.dmg ~/Desktop/HangStudio.dmg
echo "Xong: $ROOT/dist/Hằng Studio.app và ~/Desktop/HangStudio.dmg"
