#!/bin/bash
# 构建「鲸鱼娘清理器」。在仓库根目录或任意位置运行：
#   bash pet/build.sh            只构建到 pet/build/DustkeeperPet.app
#   bash pet/build.sh --install  构建后装到 ~/Applications 并启动
# 需要 Xcode 命令行工具（swiftc）。需要 Go 从源码编译配套的清理引擎。
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
OUT="pet/build"
APP="$OUT/DustkeeperPet.app"
mkdir -p "$OUT"
LOG="$OUT/build.log"
{
echo "== 构建开始 $(date '+%F %T')  $(sw_vers -productVersion 2>/dev/null) $(uname -m)"

fail() { echo "!! $*"; echo "== 构建失败"; exit 1; }

command -v swiftc >/dev/null || fail "找不到 swiftc。先运行：xcode-select --install"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

CLI="$APP/Contents/Resources/dustkeeper-pet"
command -v go >/dev/null || fail "需要 Go 编译配套的清理引擎"
CGO_ENABLED=0 go build -trimpath -o "$CLI" ./cmd/dustkeeper-pet || fail "清理引擎编译失败"
echo "== dustkeeper-pet：用 $(go version | awk '{print $3}') 从源码编译"

ARCH="$(uname -m)"

# 语音输入：她的耳朵用 sherpa-onnx 在本机跑阿里千问开源的 Qwen3-ASR（都是 Apache 2.0）。
# 第一次构建时下载 sherpa-onnx 的 macOS 动态库（几十 MB，放在 pet/vendor，以后复用）；
# 下不下来也照样构建，只是没有语音输入。模型（约 1 GB）在第一次双击她时才下载。
SHERPA="pet/vendor/sherpa-onnx"
HDR="$SHERPA/include/sherpa-onnx/c-api/c-api.h"
if [ ! -f "$HDR" ]; then
  echo "== 下载 sherpa-onnx（语音识别运行库，只下这一次）"
  rel=$(curl -fsSL --max-time 30 https://api.github.com/repos/k2-fsa/sherpa-onnx/releases/latest 2>/dev/null)
  url=$(printf '%s' "$rel" | grep -oE '"browser_download_url": *"[^"]*osx-universal2-shared\.tar\.bz2"' | head -1 | sed -E 's/.*"(https[^"]+)"/\1/')
  if [ -z "$url" ]; then
    url=$(printf '%s' "$rel" | grep -oE '"browser_download_url": *"[^"]*osx-(universal2|arm64)-shared[^"]*\.tar\.bz2"' | head -1 | sed -E 's/.*"(https[^"]+)"/\1/')
  fi
  if [ -n "$url" ] && curl -fL --max-time 900 --progress-bar "$url" -o "$OUT/sherpa.tar.bz2"; then
    mkdir -p "$SHERPA" && tar -xjf "$OUT/sherpa.tar.bz2" -C "$SHERPA" --strip-components 1
  fi
  rm -f "$OUT/sherpa.tar.bz2"
  if [ -f "$HDR" ]; then
    echo "== sherpa-onnx 下好了：$(basename "$url")"
  else
    echo "== sherpa-onnx 没下下来，这次不带语音输入（网络好了再构建一次就有）"
    rm -rf "$SHERPA"
  fi
fi

BIN="$APP/Contents/MacOS/DustkeeperPet"
build_swift() {
  swiftc -O -swift-version 5 -target "$ARCH-apple-macos13.0" -module-name DustkeeperPet -o "$BIN" "$@" pet/Sources/*.swift
}
EARS=0
if [ -f "$HDR" ] && grep -q qwen3_asr "$HDR" && [ -f "$SHERPA/lib/libsherpa-onnx-c-api.dylib" ]; then
  # Weakly linked: if the library is missing or will not load, she still starts (just without ears).
  if build_swift -D SHERPA -import-objc-header pet/Sources/ASR-Bridging.h -Xcc "-I$SHERPA/include" \
       -Xlinker -L"$SHERPA/lib" -Xlinker -weak-lsherpa-onnx-c-api \
       -Xlinker -rpath -Xlinker @executable_path/../Frameworks; then
    EARS=1
  else
    fail "语音组件编译失败"
  fi
fi
if [ "$EARS" = 1 ]; then
  mkdir -p "$APP/Contents/Frameworks"
  cp -a "$SHERPA"/lib/*.dylib "$APP/Contents/Frameworks/"
  # The libraries find each other next to themselves; the app finds them in Frameworks.
  for f in "$APP/Contents/Frameworks/"*.dylib; do
    [ -L "$f" ] && continue
    install_name_tool -id "@rpath/$(basename "$f")" "$f" 2>/dev/null
    install_name_tool -add_rpath @loader_path "$f" 2>/dev/null
    otool -L "$f" | awk 'NR>1 {print $1}' | grep -E 'sherpa|onnxruntime' | grep -v '^@' | while read -r dep; do
      install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$f"
    done
  done
  otool -L "$BIN" | awk 'NR>1 {print $1}' | grep -E 'sherpa|onnxruntime' | grep -v '^@' | while read -r dep; do
    install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$BIN"
  done
  echo "== 语音（听写、说话）：已带上（sherpa-onnx $(sed -n 's/.*SHERPA_ONNX_VERSION_STR *"\([^"]*\)".*/\1/p' "$HDR" | head -1)，$(du -sh "$APP/Contents/Frameworks" | awk '{print $1}')）"
else
  build_swift || fail "Swift 编译失败（错误在上面）"
  echo "== 语音输入：这次没带"
fi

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
# Name the app by its bundle id (not by this build's hash), so permissions she was
# given (calendar…) still hold after a rebuild.
codesign --force -s - -r='designated => identifier "com.litany.dustkeeper.pet"' "$APP" || fail "签名失败"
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
} 2>&1 | tee "$LOG"
