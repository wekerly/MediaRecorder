#!/bin/bash
# ============================================================
# gen_cert.sh
# 生成一个稳定的本地自签名代码证书，用于替代 ad-hoc 签名，
# 使 macOS TCC 权限（屏幕录制/麦克风）能稳定绑定，避免每次
# 重新编译后都要重新授权。
#
# 说明：
#   - 该证书是「自签名」证书，仅用于本地开发，不关联 Apple ID。
#   - 证书带 Code Signing 扩展用途，codesign 可直接用其名称签名。
#   - 证书生成后存储在钥匙串（login keychain）中，可长期复用。
#   - 之后 build_app.sh 会用它签名，签名身份稳定，TCC 权限保留。
#
# 用法：./Scripts/gen_cert.sh
# ============================================================
set -euo pipefail

CERT_NAME="MediaRecorder Dev Certificate"
CERT_DIR="$HOME/.mediarecorder_cert"
P12_PASS="dev"

echo "==> 生成自签名代码证书: $CERT_NAME"

mkdir -p "$CERT_DIR"
cd "$CERT_DIR"

# 1. 生成私钥（若已存在则复用）
if [ ! -f "key.pem" ]; then
    echo "  [1/4] 生成 RSA 私钥..."
    openssl genrsa -out key.pem 2048
else
    echo "  [1/4] 复用已有私钥 key.pem"
fi

# 2. 写扩展配置（带 Code Signing EKU，codesign 才认它作签名身份）
echo "  [2/4] 生成带 Code Signing 扩展用途的证书..."
cat > ext.cnf << 'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ext
prompt = no

[dn]
CN = MediaRecorder Dev Certificate
O = MediaRecorder
OU = Dev

[v3_ext]
basicConstraints = CA:FALSE
keyUsage = digitalSignature
extendedKeyUsage = codeSigning
subjectKeyIdentifier = hash
EOF

openssl req -new -x509 -key key.pem -out cert.pem -days 3650 -config ext.cnf

# 3. 导出 p12（-legacy 用旧加密算法，兼容 macOS security 工具）
echo "  [3/4] 导出 .p12..."
openssl pkcs12 -export -inkey key.pem -in cert.pem \
    -out cert.p12 -name "$CERT_NAME" -passout "pass:$P12_PASS" -legacy

# 4. 导入钥匙串（先删除旧的同名身份，再导入新的）
echo "  [4/4] 导入钥匙串..."
security delete-identity -c "$CERT_NAME" 2>/dev/null || true
security import cert.p12 -k ~/Library/Keychains/login.keychain-db \
    -P "$P12_PASS" -T /usr/bin/codesign -A 2>/dev/null \
    || security import cert.p12 -k ~/Library/Keychains/login.keychain \
        -P "$P12_PASS" -T /usr/bin/codesign -A

echo ""
echo "==============================================="
echo " 证书已生成并导入钥匙串: $CERT_NAME"
echo " 证书文件目录: $CERT_DIR"
echo ""
echo " 现在 build_app.sh 会自动用它签名。验证:"
echo "   codesign --force --sign \"$CERT_NAME\" dist/MediaRecorder.app"
echo ""
echo " 提示：首次用新证书签名后需重新授权一次屏幕录制/麦克风，"
echo "       之后权限将稳定保留，不再每次失效。"
echo "==============================================="
