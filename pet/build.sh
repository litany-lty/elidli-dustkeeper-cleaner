#!/bin/bash
# 构建「鲸鱼娘清理器」。在仓库根目录或任意位置运行：
#   bash pet/build.sh            只构建到 pet/build/DustkeeperPet.app
#   bash pet/build.sh --install  构建后装到 ~/Applications 并启动
# 需要 Xcode 命令行工具（swiftc）。需要 Go 从源码编译配套的清理引擎。
set -euo pipefail
umask 022
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
OUT="pet/build"
case "$#/${1:-}" in 0/|1/--install) ;; *) echo '用法 bash pet/build.sh [--install]' >&2; exit 2 ;; esac
[ ! -L "$OUT" ] || exit 1
mkdir -p "$OUT"
STAGE="$(mktemp -d "$OUT/.compile.XXXXXXXX")"
APP="$STAGE/DustkeeperPet.app"
LOG="$OUT/build.log"
{
echo "== 构建开始 $(date '+%F %T')  $(sw_vers -productVersion 2>/dev/null) $(uname -m)"

fail() { echo "!! $*"; echo "== 构建失败"; exit 1; }

command -v swiftc >/dev/null || fail "找不到 swiftc。先运行：xcode-select --install"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

CLI="$APP/Contents/Resources/dustkeeper-pet"
command -v go >/dev/null || fail "需要 Go 编译配套的清理引擎"
CGO_ENABLED=0 go build -trimpath -o "$CLI" ./cmd/dustkeeper-pet || fail "清理引擎编译失败"
echo "== dustkeeper-pet：用 $(go version | awk '{print $3}') 从源码编译"

HOST="$APP/Contents/Resources/whale-task"
CGO_ENABLED=0 go build -trimpath -o "$HOST" ./cmd/whale-task || fail "任务托管编译失败"
codesign --force -s - "$HOST" || fail "任务托管签名失败"

ARCH="$(uname -m)"

# Speech is optional. Use only the previously verified local native inputs.
# The source archive never contains a native runtime or a voice model.
SHERPA="pet/vendor/sherpa-onnx"
HDR="$SHERPA/include/sherpa-onnx/c-api/c-api.h"
if [ -d "$SHERPA" ]; then
  (cd "$SHERPA" && shasum -a 256 -c "$ROOT/pet/voice.sha256") || fail "语音组件与校验表不符，停止构建"
fi

BIN="$APP/Contents/MacOS/DustkeeperPet"
build_swift() {
  swiftc -O -whole-module-optimization -num-threads 3 -swift-version 5 -target "$ARCH-apple-macos13.0" -module-name DustkeeperPet -o "$BIN" "$@" pet/Sources/*.swift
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
  for lib in libonnxruntime libsherpa-onnx-c-api libsherpa-onnx-cxx-api; do
    f="$APP/Contents/Frameworks/$lib.dylib"
    cp "$SHERPA/lib/$lib.dylib" "$f"
    install_name_tool -id "@rpath/$lib.dylib" "$f"
    if ! otool -l "$f" | grep 'path @loader_path ' >/dev/null; then
      install_name_tool -add_rpath @loader_path "$f"
    fi
  done
  echo "== 语音运行库已校验并打包"
else
  build_swift || fail "Swift 编译失败（错误在上面）"
  echo "== 语音输入：这次没带"
fi

cp pet/Info.plist "$APP/Contents/Info.plist"
install -m 755 pet/GitHubLogin.command "$APP/Contents/Resources/GitHubLogin.command"
cp pet/TASKS.md pet/task_links.py pet/task_bridge.mjs "$APP/Contents/Resources/"
cp pet/RESOURCES.md pet/resource_provider.py pet/whale_task.py "$APP/Contents/Resources/"
cp pet/GO-LICENSES.txt "$APP/Contents/Resources/GO-LICENSES.txt"
cp LICENSE "$APP/Contents/Resources/LICENSE.txt" || fail "缺少代码许可"
cp pet/assets/LICENSE.md "$APP/Contents/Resources/ASSET-LICENSE.md" || fail "缺少素材许可"
copy_art() {
  local dest="$APP/Contents/Resources/$1"
  mkdir -p "$dest"
  cp "pet/assets/$1"/{manifest.json,CREDITS.md,*.png} "$dest/"
}
mkdir -p "$APP/Contents/Resources/pantry"
cp pet/assets/pantry/menu.png "$APP/Contents/Resources/pantry/menu.png" || fail "缺少食物图鉴"
copy_art whale-girl
if [ -f pet/assets/whale-girl-q/manifest.json ]; then
  copy_art whale-girl-q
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
codesign --verify --strict --deep "$APP"
"$CLI" version
# Use a sibling on the same volume. Preserve the old app and restore it if
# promotion fails. Never terminate a running chat or replace an unrelated app.
promote() {
  local src="$1" parent="$2" target="$2/DustkeeperPet.app" old=""
  [ ! -L "$target" ] || fail "目标是链接，保留原样"
  if [ -e "$target" ]; then
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist")" = "com.litany.dustkeeper.pet" ] || fail "目标不是鲸鱼娘"
    old="$(mktemp -d "$parent/.whale-backup.XXXXXXXX")/DustkeeperPet.app.previous"
    mv "$target" "$old"
    echo "== 旧版已保留在 $old"
  fi
  if ! mv "$src" "$target"; then
    if [ -n "$old" ] && [ ! -e "$target" ]; then mv "$old" "$target"; fi
    fail "无法放入目标位置"
  fi
}
promote "$APP" "$OUT"
APP="$OUT/DustkeeperPet.app"
echo "== 构建完成 $ROOT/$APP"

if [ "${1:-}" = "--install" ]; then
  if pgrep -x DustkeeperPet >/dev/null; then fail "请先退出正在运行的鲸鱼娘，已保留新构建"; fi
  parent="$HOME/Applications"
  mkdir -p "$parent" "$HOME/.local/bin"
  pending="$(mktemp -d "$parent/.whale-install.XXXXXXXX")/DustkeeperPet.app"
  ditto "$APP" "$pending"
  codesign --verify --strict --deep "$pending"
  resume=0
  if [ -d "$parent/DustkeeperPet.app" ]; then resume=1; fi
  promote "$pending" "$parent"
  link="$HOME/.local/bin/dustkeeper-pet"
  if [ ! -e "$link" ] && [ ! -L "$link" ]; then
    ln -s "$parent/DustkeeperPet.app/Contents/Resources/dustkeeper-pet" "$link"
  fi
  if [ "$resume" = 1 ]; then open "$parent/DustkeeperPet.app" --args --resume-after-upgrade
  else open "$parent/DustkeeperPet.app"; fi
fi
} 2>&1 | tee "$LOG"
