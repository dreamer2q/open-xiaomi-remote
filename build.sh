#!/bin/zsh
set -e
cd "$(dirname "$0")"
mkdir -p .build
# Embed Info-cli.plist into __TEXT so standalone CLI binaries satisfy macOS TCC prompts (Bluetooth/Speech/Mic)
swiftc ${RELEASE:+-O} -o .build/open-xiaomi-remote \
  -target arm64-apple-macosx14.0 \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Resources/Info-cli.plist \
  Sources/MiRemote/App/*.swift \
  Sources/MiRemote/Bluetooth/*.swift \
  Sources/MiRemote/Audio/*.swift \
  Sources/MiRemote/Actions/*.swift \
  Sources/MiRemote/HID/*.swift \
  Sources/MiRemote/Mapping/*.swift \
  Sources/MiRemote/Integrations/*.swift \
  Sources/MiRemote/CUA/*.swift \
  Sources/MiRemote/UI/*.swift
codesign -s - --force .build/open-xiaomi-remote 2>/dev/null || true
echo "built .build/open-xiaomi-remote"
