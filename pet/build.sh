#!/bin/bash
# 构建「鲸鱼娘清理器」。在仓库根目录或任意位置运行：
#   bash pet/build.sh            只构建到 pet/build/DustkeeperPet.app
#   bash pet/build.sh --install  构建后装到 ~/Applications 并启动
# 需要 Xcode 命令行工具（swiftc）。装了 Go 就用源码编 dustkeeper-pet，没装就用 pet/bin 里预编译的。
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
OUT="pet/build"
APP="$OUT/DustkeeperPet.app"
mkdir -p "$OUT"
LOG="$OUT/build.log"
exec > >(tee "$LOG") 2>&1
echo "== 构建开始 $(date '+%F %T')  $(sw_vers -productVersion 2>/dev/null) $(uname -m)"

fail() { echo "!! $*"; echo "== 构建失败"; exit 1; }

command -v swiftc >/dev/null || fail "找不到 swiftc。先运行：xcode-select --install"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

CLI="$APP/Contents/Resources/dustkeeper-pet"
if command -v go >/dev/null && CGO_ENABLED=0 go build -trimpath -o "$CLI" ./cmd/dustkeeper-pet; then
  echo "== dustkeeper-pet：用 $(go version | awk '{print $3}') 从源码编译"
elif [ -x pet/bin/dustkeeper-pet-darwin-arm64 ]; then
  cp pet/bin/dustkeeper-pet-darwin-arm64 "$CLI"
  echo "== dustkeeper-pet：用预编译版本"
else
  fail "编不出 dustkeeper-pet，也没有预编译版本"
fi

ARCH="$(uname -m)"
swiftc -O -swift-version 5 -target "$ARCH-apple-macos13.0" -module-name DustkeeperPet \
  -o "$APP/Contents/MacOS/DustkeeperPet" pet/Sources/*.swift || fail "Swift 编译失败（错误在上面）"

cp pet/Info.plist "$APP/Contents/Info.plist"
cp -R pet/assets/whale-girl "$APP/Contents/Resources/whale-girl"
if [ -f pet/assets/whale-girl-q/manifest.json ]; then
  cp -R pet/assets/whale-girl-q "$APP/Contents/Resources/whale-girl-q"
  echo "== 全身 Q 版素材已打包（$(ls pet/assets/whale-girl-q/*.png | wc -l | tr -d ' ') 个动作，$(du -sh pet/assets/whale-girl-q | awk '{print $1}')）"
fi
if [ -f pet/brain/pet-brain.ts ]; then
  mkdir -p "$APP/Contents/Resources/brain"
  cp pet/brain/soul.md pet/brain/pet-brain.ts "$APP/Contents/Resources/brain/"
  echo "== 大脑文件已打包（本机装了 pi 并填了 DeepSeek key 才会用）"
fi
cp pet/assets/icons/menubar.png pet/assets/icons/menubar@2x.png pet/assets/icons/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --deep -s - "$APP" || fail "签名失败"
echo "== 构建完成：$ROOT/$APP"

if [ "${1:-}" = "--install" ]; then
  pkill -x DustkeeperPet 2>/dev/null && sleep 1
  mkdir -p "$HOME/Applications" "$HOME/.local/bin"
  rm -rf "$HOME/Applications/DustkeeperPet.app"
  cp -R "$APP" "$HOME/Applications/" || fail "复制到 ~/Applications 失败"
  ln -sf "$HOME/Applications/DustkeeperPet.app/Contents/Resources/dustkeeper-pet" "$HOME/.local/bin/dustkeeper-pet"
  open "$HOME/Applications/DustkeeperPet.app"
  echo "== 已安装到 ~/Applications 并启动；命令行可用 dustkeeper-pet"
fi
