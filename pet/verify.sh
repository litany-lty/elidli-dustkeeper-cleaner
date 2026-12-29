#!/bin/bash
# Offline with pre-cached Go modules and the macOS developer tools.
set -euo pipefail
cd "$(dirname "$0")/.."
# Ordinary fixtures must not inherit a hidden ancestor, which would
# intentionally block a manual keeper check under Documents.
parent="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
if [[ "$parent" == */.* || "${1:-}" == "--agent" ]]; then parent=/private/tmp; fi
scratch="$(mktemp -d "$parent/whale-check.XXXXXXXX")"
export TMPDIR="$scratch"
printf '测试目录 %s\n' "$scratch"
mkdir -p "$scratch/home"
export GOPATH="$(go env GOPATH)" GOCACHE="$(go env GOCACHE)" GOWORK=off
export HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home"
go mod verify
if command -v python3 >/dev/null; then python3 -IB pet/Tests/test_task_links.py; python3 -IB pet/Tests/test_resource_provider.py; else echo '未验证可选的本机 Python 索引生成器'; fi
if command -v node >/dev/null; then node pet/Tests/test_task_bridge.mjs; else echo '未验证可选的 Codex 交接适配器'; fi
go vet ./internal/forage ./cmd/dustkeeper-pet ./cmd/whale-task
go test -timeout=22m -count=1 -race ./internal/forage ./cmd/dustkeeper-pet ./cmd/whale-task
swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" -o "$scratch/EditingChecks" \
  pet/Tests/Editing/main.swift pet/Sources/EditingCommands.swift
"$scratch/EditingChecks"
swiftc -whole-module-optimization -Onone -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
  -o "$scratch/ArchiveChecks" pet/Tests/Archive/main.swift \
  pet/Sources/Archive{Inventory,Git,Service,Removal,Space,GitHub,Core,Queue}.swift pet/Sources/ReviewedFiles.swift pet/Sources/BatchChoices.swift pet/Sources/CleanupImpact.swift
"$scratch/ArchiveChecks"
sources=()
for source in pet/Sources/*.swift; do
  if [ "$source" != pet/Sources/main.swift ]; then sources+=("$source"); fi
done
swiftc -whole-module-optimization -Onone -num-threads 3 -swift-version 5 -target "$(uname -m)-apple-macos13.0" -module-name WhaleChecks \
  -D CLOSEOUT_TESTS -o "$scratch/WhaleChecks" pet/Tests/main.swift \
  pet/Tests/CloseoutChecks.swift pet/Tests/CloseoutPreview.swift \
  pet/Tests/AgentChecks.swift pet/Tests/GrowthSelectionChecks.swift pet/Tests/ResourceAdviceChecks.swift pet/Tests/LegacySurveyChecks.swift "${sources[@]}"
"$scratch/WhaleChecks"
if [[ "${1:-}" == "--hover" ]]; then
  for asset in whale-girl-q whale-girl pantry; do
    ln -s "$PWD/pet/assets/$asset" "$scratch/$asset"
  done
  "$scratch/WhaleChecks" --meal-hover
  "$scratch/WhaleChecks" --menu-hover
fi
if [[ "${1:-}" == "--agent" ]]; then
  pi_bin="$(command -v pi)" || { echo "需要本机 Pi 才能运行隔离对话验收"; exit 1; }
  node_home="$HOME/.nvm/versions/node/$(node -p process.version)"
  mkdir -p "$node_home" "$scratch/brain" "$scratch/preview"
  ln -s "$(dirname "$pi_bin")" "$node_home/bin"
  for asset in whale-girl-q whale-girl pantry; do
    ln -s "$PWD/pet/assets/$asset" "$scratch/$asset"
  done
  cp pet/brain/{soul.md,pet-brain.ts} "$scratch/brain/"
  "$scratch/WhaleChecks" --agent-preview "$scratch/preview"
fi
