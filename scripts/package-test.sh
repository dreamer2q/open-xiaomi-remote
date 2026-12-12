#!/bin/bash
# 生成可立即实机验收的 ad-hoc 测试包。

set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="${APP_NAME:-OpenXiaomiRemote}"
BUNDLE_ID="${BUNDLE_ID:-com.openxiaomiremote.app}"
EXEC_NAME="${EXEC_NAME:-open-xiaomi-remote}"
DIST="dist"
APP="$DIST/${APP_NAME}-Test.app"
SHORT_VERSION="$(git describe --tags --always --dirty 2>/dev/null || echo test)"
BUILD_VERSION="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

echo "-- 构建 release 测试二进制"
RELEASE=1 ./build.sh
.build/open-xiaomi-remote --self-test >/dev/null

echo "-- 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
sed -e "s/@SHORT_VERSION@/$SHORT_VERSION-test/" \
    -e "s/@BUILD_VERSION@/$BUILD_VERSION/" \
    Resources/Info-app.plist > "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME Test" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $EXEC_NAME" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
cp .build/open-xiaomi-remote "$APP/Contents/MacOS/$EXEC_NAME"
chmod +x "$APP/Contents/MacOS/$EXEC_NAME"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

echo "-- ad-hoc 签名（仅限本轮测试）"
codesign --force --identifier "$BUNDLE_ID" --sign - "$APP"
codesign --verify --strict "$APP"

ZIP="$DIST/${APP_NAME}-Test-$SHORT_VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

ROUNDTRIP="$(mktemp -d)"
trap 'rm -rf "$ROUNDTRIP"' EXIT
ditto -x -k "$ZIP" "$ROUNDTRIP"
codesign --verify --strict "$ROUNDTRIP/${APP_NAME}-Test.app"

echo "✅ 测试 App: $APP"
echo "✅ 安装包: $ZIP"
