#!/bin/bash
# 双击运行：构建鲸鱼娘清理器，装到 ~/Applications 并启动。
cd "$(dirname "$0")/.." || exit 1
bash pet/build.sh --install
echo
read -n 1 -s -r -p "按任意键关闭这个窗口"
