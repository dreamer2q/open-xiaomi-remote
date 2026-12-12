#!/bin/bash
# package.sh — 组装并签名 OpenXiaomiRemote.app，产出可分发 zip。
#
# 产物：dist/${APP_NAME}.app + dist/${APP_NAME}-<version>.zip
#
# 支持通过环境变量覆盖默认值（用于保留既有 Bundle ID 与签名证书，避免触发 macOS TCC 重新授权）：
#   BUNDLE_ID="com.openxiaomiremote.app"
#   SIGN_IDENTITY="OpenXiaomiRemote Dev"
#   APP_NAME="OpenXiaomiRemote"
#   EXEC_NAME="open-xiaomi-remote"

set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="${APP_NAME:-OpenXiaomiRemote}"
BUNDLE_ID="${BUNDLE_ID:-com.openxiaomiremote.app}"
SIGN_IDENTITY="${SIGN_IDENTITY:-OpenXiaomiRemote Dev}"
EXEC_NAME="${EXEC_NAME:-open-xiaomi-remote}"
DIST="dist"
APP="$DIST/${APP_NAME}.app"

UNSIGNED=0
[ "${1:-}" = "--unsigned" ] && UNSIGNED=1

if [ "$UNSIGNED" = "0" ] && ! security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_IDENTITY"; then
    echo "❌ 错误：找不到可用的代码签名证书 \"$SIGN_IDENTITY\"。" >&2
    echo "" >&2
    echo "   固定证书签名可让 macOS TCC 权限（辅助功能/输入监控）跨重编译存活。" >&2
    echo "   请先执行：./scripts/setup-signing.sh" >&2
    echo "   或使用 --unsigned 进行 ad-hoc 签名（CI/预览用），或通过 SIGN_IDENTITY 指定已有证书。" >&2
    exit 1
fi

echo "-- 构建 release 二进制"
RELEASE=1 ./build.sh

SHORT_VERSION="$(git describe --tags --always --dirty 2>/dev/null || echo "0.0.0")"
BUILD_VERSION="$(git rev-list --count HEAD 2>/dev/null || echo "1")"
echo "-- 版本: $SHORT_VERSION (build $BUILD_VERSION)"

echo "-- 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

sed -e "s/@SHORT_VERSION@/$SHORT_VERSION/" \
    -e "s/@BUILD_VERSION@/$BUILD_VERSION/" \
    Resources/Info-app.plist > "$APP/Contents/Info.plist"

/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $EXEC_NAME" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

cp .build/open-xiaomi-remote "$APP/Contents/MacOS/$EXEC_NAME"
chmod +x "$APP/Contents/MacOS/$EXEC_NAME"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

if [ -f "Resources/default-config.json" ]; then
    cp Resources/default-config.json "$APP/Contents/Resources/"
fi

find "$APP" -name '._*' -delete 2>/dev/null || true

if [ "$UNSIGNED" = "1" ]; then
    echo "⚠️  --unsigned：ad-hoc 签名（CI/预览通道，TCC 授权不跨版本存活）"
    codesign --force --identifier "$BUNDLE_ID" --sign - "$APP"
else
    echo "-- 签名（证书: ${SIGN_IDENTITY}, identifier: ${BUNDLE_ID}）"
    codesign --force \
        --identifier "$BUNDLE_ID" \
        --sign "$SIGN_IDENTITY" \
        "$APP"

    DR="$(codesign -d -r- "$APP" 2>&1 | grep '^designated' || true)"
    if ! echo "$DR" | grep -q 'certificate leaf'; then
        echo "❌ 错误：签名后的 Designated Requirement 未锚定 certificate leaf：" >&2
        echo "   $DR" >&2
        exit 1
    fi
    echo "   DR: $DR"
fi
codesign --verify --strict "$APP"

SUFFIX=""; [ "$UNSIGNED" = "1" ] && SUFFIX="-unsigned"
ZIP="$DIST/${APP_NAME}-$SHORT_VERSION$SUFFIX.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "✅ 完成: $APP"
echo "✅ 分发包: $ZIP"
