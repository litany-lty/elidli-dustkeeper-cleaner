#!/bin/bash
# Read-only preflight. Never signs a bundle, uploads it or changes Gatekeeper.
set -euo pipefail
cd "$(dirname "$0")/.."
app=pet/build/DustkeeperPet.app
die(){ printf '未通过。%s\n' "$*" >&2; exit 1; }
case "$#/${1:-}" in 1/--local|1/--distribution) ;; *) die '用法 bash pet/distribution.sh --local 或 --distribution' ;; esac
res="$app/Contents/Resources"
cli="$res/dustkeeper-pet"
[[ -d "$app" && ! -L "$app" && ! -L pet/build ]] || die "请先检查本机应用目录"
for item in CFBundleVersion CFBundleShortVersionString CFBundleIdentifier CFBundleExecutable; do
    actual=$(/usr/libexec/PlistBuddy -c "Print :$item" "$app/Contents/Info.plist")
    expected=$(/usr/libexec/PlistBuddy -c "Print :$item" pet/Info.plist)
    [[ -n "$expected" && "$actual" == "$expected" ]] || die "源码与安装包的 $item 不一致"
done
for source in pet/whale_task.py:whale_task.py pet/RESOURCES.md:RESOURCES.md pet/resource_provider.py:resource_provider.py LICENSE:LICENSE.txt pet/GO-LICENSES.txt:GO-LICENSES.txt pet/assets/LICENSE.md:ASSET-LICENSE.md pet/assets/pantry/menu.png:pantry/menu.png pet/brain/pet-brain.ts:brain/pet-brain.ts pet/brain/soul.md:brain/soul.md; do
    cmp -s "${source%:*}" "$res/${source#*:}" || die "应用资源不一致 $source"
done
for variant in whale-girl whale-girl-q; do
    for art in pet/assets/"$variant"/{CREDITS.md,manifest.json,*.png}; do
        cmp -s "$art" "$res/$variant/${art##*/}" || die "角色文件不一致 $art"
    done
done
[[ -x "$cli" && -x "$app/Contents/MacOS/DustkeeperPet" ]] || die "缺少引擎或主程序"
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/codesign --verify --strict "$cli"
[[ -x "$res/whale-task" ]] || die '缺少任务托管'
/usr/bin/codesign --verify --strict "$res/whale-task"
echo '本机构建、资源、许可和签名完整性检查通过。'
if [[ $1 == --local ]]; then
    echo '只完成本地检查，尚未验证公开分发条件。'
    exit 0
fi
# Distribution work is a separate explicit operation. Only a no-voice build is
# eligible until redistribution of native voice dependencies is reviewed.
[[ ! -e "$app/Contents/Frameworks" && ! -L "$app/Contents/Frameworks" ]] || die '含本地语音库。需另行审核依赖及分发许可。'
for binary in "$app" "$cli" "$res/whale-task"; do
    details=$(/usr/bin/codesign -dvvv "$binary" 2>&1)
    grep -q '^Authority=Developer ID Application:' <<<"$details" || die '缺少 Developer ID Application 签名'
    grep -q 'flags=.*runtime' <<<"$details" || die '未启用强化运行时'
    grep -q '^Timestamp=' <<<"$details" || die '缺少安全时间戳'
    team=$(sed -n 's/^TeamIdentifier=//p' <<<"$details")
    [[ -n "$team" && "$team" != "not set" && "$team" == "${priorTeam:-$team}" ]] || die '主程序与引擎签名团队不一致'
    priorTeam="$team"
done
/usr/bin/xcrun stapler validate "$app" || die '没有可验证的公证票据'
/usr/sbin/spctl --assess --verbose --type execute "$app" || die '本机系统分发评估未通过'
echo '当前机器的分发检查已通过。仍须在独立 Mac 上试装并复核各项授权。'
