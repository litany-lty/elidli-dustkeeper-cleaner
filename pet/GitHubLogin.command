#!/bin/bash
# Explicitly launched by the user. The app never receives the login code.
set -eu
cd /
unset GH_TOKEN GITHUB_TOKEN GH_DEBUG GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
export GH_CONFIG_DIR="$HOME/.config/gh" GH_NO_UPDATE_NOTIFIER=1
for tool in /opt/homebrew/bin/gh /usr/local/bin/gh /opt/local/bin/gh; do
  if [[ -x "$tool" ]]; then
    echo "请在浏览器完成 GitHub 登录。回到鲸鱼娘后，点击「核对账户」。"
    exec "$tool" auth login --hostname github.com --web --git-protocol https --skip-ssh-key
  fi
done
echo "请先从 https://cli.github.com/ 安装 GitHub CLI。"
exit 1
