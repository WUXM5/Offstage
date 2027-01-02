#!/bin/bash
# 打包 Offstage.app 和给同事装的 DMG：bash scripts/build-app.sh
# 产物在 dist/。没有 Developer ID：
# - 设了 OFFSTAGE_SIGN_IDENTITY（钥匙串里的证书名）就用它签。发版用固定的自签名证书，系统按证书认 App，
#   更新后「屏幕录制」「辅助功能」权限还在。
# - 没设就是临时签名（ad-hoc），每次重新打包都要重新授权。
# - 设了 OFFSTAGE_UPDATE_FEED（appcast 地址）才打开自动更新，只有发版构建设它。
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=0.10.10
BUILD=33
BUNDLE_ID="${OFFSTAGE_BUNDLE_ID:-io.github.wuxm5.vdrec}"
SIGN="${OFFSTAGE_SIGN_IDENTITY:--}"
ARCHS=(--arch arm64 --arch x86_64)
DIST="$PWD/dist"
APP="$DIST/Offstage.app"

swift build -c release "${ARCHS[@]}"
BIN="$(swift build -c release "${ARCHS[@]}" --show-bin-path)"

rm -rf "${APP:?}"
# 命令行放 Helpers：文件系统默认不分大小写，offstage 和 Offstage 放同一个目录会互相覆盖
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN/OffstageApp" "$APP/Contents/MacOS/Offstage"
cp "$BIN/offstage" "$APP/Contents/Helpers/offstage"
cp Resources/SKILL.md "$APP/Contents/Resources/SKILL.md"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" -e "s/__BUNDLE_ID__/$BUNDLE_ID/" \
    Resources/Info.plist > "$APP/Contents/Info.plist"
if [ -n "${OFFSTAGE_UPDATE_FEED:-}" ]; then
    PB=/usr/libexec/PlistBuddy
    $PB -c "Add :SUFeedURL string $OFFSTAGE_UPDATE_FEED" "$APP/Contents/Info.plist"
    $PB -c "Add :SUEnableAutomaticChecks bool true" "$APP/Contents/Info.plist"
    $PB -c "Add :SUAutomaticallyUpdate bool true" "$APP/Contents/Info.plist"
    $PB -c "Add :SUScheduledCheckInterval integer 3600" "$APP/Contents/Info.plist"
fi

# Sparkle 原样放进 Frameworks，保留它自己的签名
ditto "$BIN/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Offstage"
cp .build/checkouts/Sparkle/LICENSE "$APP/Contents/Resources/LICENSE-Sparkle.txt"

ICONSET="$(mktemp -d)/AppIcon.iconset"
swift scripts/make-icon.swift "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign "$SIGN" "$APP/Contents/Helpers/offstage"
codesign --force --sign "$SIGN" "$APP"

STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="$DIST/Offstage-$VERSION.dmg"
rm -f "${DMG:?}"
hdiutil create -volname "Offstage $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

echo "app: $APP"
echo "dmg: $DMG"
