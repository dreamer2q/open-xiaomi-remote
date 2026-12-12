#!/bin/bash
# setup-signing.sh — 一次性创建 "OpenXiaomiRemote Dev" 自签名代码签名证书并导入登录钥匙串。

set -euo pipefail

CERT_CN="${SIGN_IDENTITY:-OpenXiaomiRemote Dev}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
TMPDIR_SIGN="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_SIGN"' EXIT

echo "== OpenXiaomiRemote 签名证书一次性安装 =="

if security find-identity -v -p codesigning 2>/dev/null | grep -q "$CERT_CN"; then
    echo "✅ 证书 \"$CERT_CN\" 已存在且可用于代码签名，无需重复创建。"
    exit 0
fi

if security find-certificate -c "$CERT_CN" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "⚠️  钥匙串里已有 \"$CERT_CN\" 证书，但尚未被信任用于代码签名。"
else
    echo "-- 1/3 生成 10 年有效期自签名代码签名证书（openssl）"
    openssl req -x509 -newkey rsa:2048 -days 3650 -nodes \
        -keyout "$TMPDIR_SIGN/dev.key" -out "$TMPDIR_SIGN/dev.crt" \
        -subj "/CN=$CERT_CN" \
        -addext "keyUsage=critical,digitalSignature" \
        -addext "extendedKeyUsage=codeSigning"

    echo "-- 2/3 打包 p12"
    openssl pkcs12 -export -legacy \
        -in "$TMPDIR_SIGN/dev.crt" -inkey "$TMPDIR_SIGN/dev.key" \
        -out "$TMPDIR_SIGN/dev.p12" -passout pass:openxiaomiremote

    echo "-- 3/3 导入登录钥匙串"
    security import "$TMPDIR_SIGN/dev.p12" \
        -k "$KEYCHAIN" \
        -P openxiaomiremote -T /usr/bin/codesign
    echo "✅ 证书已导入登录钥匙串。"
fi

cat <<EOF

========================================================================
还差两步需要手动完成（一次性，之后 build/package 全自动）：

【手动步骤 1】把证书设为"始终信任"（GUI 操作）
  1. 执行: open -a "Keychain Access"
  2. 左侧选"登录"钥匙串 → 找到证书 "${CERT_CN}" → 双击
  3. 展开"信任" → 把"代码签名 (Code Signing)"设为"始终信任"

【手动步骤 2】设置钥匙串 partition list
    security set-key-partition-list -S apple-tool:,apple: -s \\
      ~/Library/Keychains/login.keychain-db

【验证】
  security find-identity -v -p codesigning
========================================================================
EOF
