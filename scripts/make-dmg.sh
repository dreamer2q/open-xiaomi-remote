#!/bin/bash
# make-dmg.sh — 把 dist/${APP_NAME}.app 组装成可分发的 DMG。

set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="${APP_NAME:-OpenXiaomiRemote}"
BUNDLE_ID="${BUNDLE_ID:-com.openxiaomiremote.app}"
SIGN_IDENTITY="${SIGN_IDENTITY:-OpenXiaomiRemote Dev}"

DIST="dist"
APP="$DIST/${APP_NAME}.app"
VOL_NAME="$APP_NAME"

ALLOW_UNSIGNED=0
[ "${1:-}" = "--unsigned" ] && ALLOW_UNSIGNED=1

[ -d "$APP" ] || { echo "❌ 找不到 ${APP}，先跑 scripts/package.sh" >&2; exit 1; }

check_dr() {
    local dr bid
    dr="$(codesign -d -r- "$1" 2>&1 | grep '^designated' || true)"
    if ! echo "$dr" | grep -q 'certificate leaf'; then
        echo "❌ 错误：$1 的 DR 未锚定 certificate leaf（当前: ${dr:-<空>}）。" >&2
        return 1
    fi
    if echo "$dr" | grep -q 'cdhash'; then
        echo "❌ 错误：$1 的 DR 含 cdhash——重编译必掉 TCC 授权。" >&2
        return 1
    fi
    bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$bid" != "$BUNDLE_ID" ]; then
        echo "❌ 错误：bundle id 漂移（当前: ${bid:-<空>}，期望: $BUNDLE_ID）。" >&2
        return 1
    fi
    return 0
}

if [ "$ALLOW_UNSIGNED" = "0" ]; then
    if ! codesign --verify --strict "$APP" 2>/dev/null; then
        echo "❌ 错误：$APP 签名无效。" >&2
        exit 1
    fi
    check_dr "$APP" || exit 1
else
    echo "⚠️  --unsigned：跳过签名校验，产物仅供开发预览，切勿分发。"
fi

SHORT_VERSION="$(git describe --tags --always --dirty 2>/dev/null || echo "0.0.0")"
SUFFIX=""
[ "$ALLOW_UNSIGNED" = "1" ] && SUFFIX="-unsigned"
DMG="$DIST/${APP_NAME}-$SHORT_VERSION$SUFFIX.dmg"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp -R "$APP" "$STAGE/${APP_NAME}.app"
ln -s /Applications "$STAGE/Applications"

cat > "$STAGE/README.txt" <<TXT
${APP_NAME} Installation
==================

1. Drag ${APP_NAME}.app into the Applications folder.
2. On first launch, right-click (or Control-click) ${APP_NAME}.app -> Open -> Open.
3. Grant Bluetooth, Input Monitoring, and Accessibility permissions in the onboarding wizard.
TXT

rm -f "$DMG"
hdiutil create \
    -volname "$VOL_NAME" \
    -srcfolder "$STAGE" \
    -fs HFS+ \
    -format UDZO \
    -ov \
    "$DMG" >/dev/null

echo "✅ 完成: $DMG"
