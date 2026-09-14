#!/bin/bash
# ============================================================
# clean_rebuild.sh
# 一键操作：清空 MediaRecorder 的程序缓存与 TCC 授权，并重新编译打包
# 用法：
#   ./Scripts/clean_rebuild.sh            # 默认 release 编译
#   ./Scripts/clean_rebuild.sh debug      # debug 编译
# ============================================================
set -uo pipefail
cd "$(dirname "$0")/.."

APP_NAME="MediaRecorder"
BUNDLE_ID="com.example.MediaRecorder"
CONFIG="${1:-release}"

echo "==============================================="
echo " MediaRecorder 清理 + 重新编译"
echo " 配置: $CONFIG"
echo "==============================================="

# ---------- 1. 重置 TCC 授权 ----------
echo ""
echo "[1/3] 重置 TCC 授权 (Microphone / ScreenCapture / Camera / All)..."
tccutil reset Microphone    "$BUNDLE_ID" || true
tccutil reset ScreenCapture "$BUNDLE_ID" || true
tccutil reset Camera        "$BUNDLE_ID" || true
tccutil reset All           "$BUNDLE_ID" || true

# ---------- 2. 清理缓存 / 容器 / 偏好设置 ----------
echo ""
echo "[2/3] 清理缓存 / 容器 / 偏好设置..."
for p in \
    "$HOME/Library/Containers/$BUNDLE_ID" \
    "$HOME/Library/Caches/$BUNDLE_ID" \
    "$HOME/Library/Application Support/$APP_NAME" \
    "$HOME/Library/Preferences/$BUNDLE_ID.plist" \
    "$HOME/Library/HTTPStorages/$BUNDLE_ID" \
    "$HOME/Library/WebKit/$BUNDLE_ID" \
    "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState" ; do
    if [ -e "$p" ]; then
        rm -rf "$p"
        echo "  已删除: $p"
    fi
done
# Group Containers 支持通配符，无匹配时静默忽略
rm -rf "$HOME/Library/Group Containers/$BUNDLE_ID"* 2>/dev/null || true

echo ""
echo "  残留扫描（应为空）:"
find "$HOME/Library" -maxdepth 3 \
    \( -iname "*$APP_NAME*" -o -iname "*$BUNDLE_ID*" \) \
    -print 2>/dev/null | sed 's/^/    /' || true

# ---------- 3. 清理构建产物并重新编译 ----------
echo ""
echo "[3/3] 清理构建产物并重新编译 ($CONFIG)..."
swift package clean
./Scripts/build_app.sh "$CONFIG"

echo ""
echo "==============================================="
echo " 完成！运行: open dist/$APP_NAME.app"
echo "==============================================="
