#!/bin/bash
# install-silent.sh — 静默平滑热替换 /Applications/${APP_NAME}.app 并由 launchd GUI 域托管拉起。
#
# 支持通过环境变量覆盖默认值（保持既有 Bundle ID / 签名证书，避免触发 macOS TCC 重新授权）：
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

SRC="dist/${APP_NAME}.app"
DST="/Applications/${APP_NAME}.app"
BAK="/Applications/${APP_NAME}.app.bak"
LABEL="$BUNDLE_ID"
DOMAIN="gui/$(id -u)"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST="$LAUNCH_AGENTS_DIR/$LABEL.plist"
LOG_DIR="$HOME/Library/Logs/${APP_NAME}"

if [ ! -d "$SRC" ]; then
    echo "❌ 错误：找不到 $SRC，请先运行 ./scripts/package.sh" >&2
    exit 1
fi

codesign --verify --deep --strict "$SRC"
SIGN_INFO="$(codesign -dvv "$SRC" 2>&1)"
if ! grep -q "Authority=${SIGN_IDENTITY}" <<< "$SIGN_INFO"; then
    echo "❌ 错误：$SRC 未使用指定证书 ${SIGN_IDENTITY} 签名，拒绝安装" >&2
    exit 1
fi

if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
    echo "-- 正在卸载旧 LaunchAgent ($DOMAIN/$LABEL)..."
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    for _ in $(seq 1 30); do
        launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || break
        sleep 0.1
    done
fi

if pgrep -x "$EXEC_NAME" >/dev/null 2>&1; then
    echo "-- 正在静默退出旧版 ${APP_NAME}..."
    pkill -TERM -x "$EXEC_NAME" 2>/dev/null || true
    for _ in $(seq 1 30); do
        pgrep -x "$EXEC_NAME" >/dev/null 2>&1 || break
        sleep 0.1
    done
    if pgrep -x "$EXEC_NAME" >/dev/null 2>&1; then
        echo "⚠️  旧进程未在 3s 内退出，强制结束"
        pkill -KILL -x "$EXEC_NAME" 2>/dev/null || true
        sleep 0.3
    fi
fi

if [ -d "$DST" ]; then
    rm -rf "$BAK"
    ditto "$DST" "$BAK"
    echo "-- 已备份旧版到 $BAK"
fi

rm -rf "$DST"
ditto "$SRC" "$DST"
codesign --verify --deep --strict "$DST"
echo "-- 已热替换 $DST"

mkdir -p "$LAUNCH_AGENTS_DIR" "$LOG_DIR"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${DST}/Contents/MacOS/${EXEC_NAME}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>Crashed</key>
        <true/>
    </dict>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>LimitLoadToSessionType</key>
    <array>
        <string>Aqua</string>
    </array>
    <key>ThrottleInterval</key>
    <integer>3</integer>
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/stdout.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/stderr.log</string>
</dict>
</plist>
EOF
plutil -lint "$PLIST" >/dev/null

INSTALL_MARKER="$(mktemp)"
trap 'rm -f "$INSTALL_MARKER"' EXIT

if ! launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null; then
    sleep 0.5
    launchctl bootstrap "$DOMAIN" "$PLIST"
fi

NEW_PID=""
for _ in $(seq 1 30); do
    NEW_PID="$(pgrep -x "$EXEC_NAME" | head -n1 || true)"
    [ -n "$NEW_PID" ] && break
    sleep 0.2
done

if [ -z "$NEW_PID" ]; then
    echo "❌ 错误：LaunchAgent 拉起失败，未检测到 $EXEC_NAME 进程" >&2
    exit 1
fi
echo "-- 已通过 LaunchAgent 拉起（初始 PID: $NEW_PID），等待 8 秒稳定性验收..."

sleep 8

STABLE_PID="$(pgrep -x "$EXEC_NAME" | head -n1 || true)"
if [ -z "$STABLE_PID" ] || [ "$STABLE_PID" != "$NEW_PID" ]; then
    echo "❌ 错误：8 秒后进程不稳定（初始 PID: $NEW_PID，当前 PID: ${STABLE_PID:-无}）" >&2
    exit 1
fi

PPID_VAL="$(ps -o ppid= -p "$STABLE_PID" | tr -d ' ')"
if [ "$PPID_VAL" != "1" ]; then
    echo "❌ 错误：进程 PPID=$PPID_VAL（预期为 1，由 launchd 托管）" >&2
    exit 1
fi

NEW_CRASHES="$(find "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports \
    -maxdepth 1 -type f \( -iname "*${APP_NAME}*" -o -iname "*${EXEC_NAME}*" \) -newer "$INSTALL_MARKER" 2>/dev/null || true)"
if [ -n "$NEW_CRASHES" ]; then
    echo "❌ 错误：检测到新 Crash Report：" >&2
    echo "$NEW_CRASHES" >&2
    exit 1
fi

DOCTOR_OUT="$("$DST/Contents/MacOS/${EXEC_NAME}" --doctor 2>&1)" || {
    echo "❌ 错误：--doctor 体检未通过：" >&2
    echo "$DOCTOR_OUT" >&2
    exit 1
}

echo "✅ 已静默上线并稳定运行（PID: $STABLE_PID, PPID: $PPID_VAL）"
