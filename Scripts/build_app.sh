#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="MediaRecorder"
CONFIG="${1:-release}"

echo "==> 编译 ($CONFIG)"
swift build -c "$CONFIG"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/$APP_NAME"

APP_DIR="dist/$APP_NAME.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN" "$APP_DIR/Contents/MacOS/$APP_NAME"
cp "Resources/Info.plist" "$APP_DIR/Contents/Info.plist"

# 签名：优先使用稳定的自签名证书（TCC 权限可长期保留，无需每次重新授权），
# 找不到证书时回退到 ad-hoc 签名（权限可能每次失效，需重新授权）。
# 注意：自签名证书不会被 `security find-identity -v` 列出（非受信任 CA），
#       但 codesign 仍可用其名称签名，故这里直接用 codesign 尝试。
CERT_NAME="MediaRecorder Dev Certificate"
if codesign --force --sign "$CERT_NAME" "$APP_DIR" 2>/dev/null; then
    echo "==> 已使用自签名证书签名: $CERT_NAME"
else
    echo "==> 未找到自签名证书，回退到 ad-hoc 签名（权限可能每次失效）"
    echo "    提示：运行 ./Scripts/gen_cert.sh 生成稳定证书，可避免每次重新授权"
    codesign --force --sign - "$APP_DIR"
fi

echo "==> 构建完成: $APP_DIR"
echo "运行: open $APP_DIR"
