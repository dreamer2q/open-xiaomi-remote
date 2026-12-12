#!/bin/bash
# package-lint.sh — 验证 scripts/package.sh 的产物 .app 是否合格。

set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="${APP_NAME:-OpenXiaomiRemote}"
BUNDLE_ID="${BUNDLE_ID:-com.openxiaomiremote.app}"
EXEC_NAME="${EXEC_NAME:-open-xiaomi-remote}"
APP="dist/${APP_NAME}.app"
FAIL=0
note() { echo "  $1"; }
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1" >&2; FAIL=1; }

[ -d "$APP" ] || { echo "❌ 找不到 ${APP}，先跑 scripts/package.sh" >&2; exit 1; }

if codesign --verify --strict --verbose=2 "$APP" 2>/dev/null; then
    pass "codesign --verify --strict"
else
    fail "codesign --verify --strict"
fi

PLIST="$APP/Contents/Info.plist"
if plutil -lint "$PLIST" >/dev/null 2>&1; then
    pass "plutil -lint Info.plist"
else
    fail "plutil -lint Info.plist"
fi
for KEY in CFBundleIdentifier NSBluetoothAlwaysUsageDescription LSMinimumSystemVersion CFBundleVersion; do
    if /usr/libexec/PlistBuddy -c "Print :$KEY" "$PLIST" >/dev/null 2>&1; then
        pass "Info.plist 含 $KEY ($(/usr/libexec/PlistBuddy -c "Print :$KEY" "$PLIST"))"
    else
        fail "Info.plist 缺 $KEY"
    fi
done
BID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$PLIST" 2>/dev/null || true)"
[ "$BID" = "$BUNDLE_ID" ] && pass "bundle id 匹配 $BUNDLE_ID" || fail "bundle id 漂移: $BID"

BIN="$APP/Contents/MacOS/$EXEC_NAME"
if [ -x "$BIN" ] && file "$BIN" | grep -q 'Mach-O'; then
    pass "主可执行存在且为 Mach-O 可执行"
else
    fail "主可执行缺失/不可执行"
fi

if [ "$FAIL" = "0" ]; then
    echo "✅ package-lint 全部通过"
else
    echo "❌ package-lint 存在失败项" >&2
fi
exit "$FAIL"
