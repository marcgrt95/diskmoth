#!/bin/bash
set -euo pipefail
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-budget.XXXXXXXX)
cleanup() {
    if [[ "$work" == /private/tmp/diskmoth-budget.???????? && ! -L "$work" && "$(cd "$work" && pwd -P)" == "$work" ]]; then
        rm -rf "$work"
    fi
}
trap cleanup EXIT
export DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/root" DISKMOTH_RUHE=0
mkdir -p "$work/root"
repo="$work/root/Documents/Code-Projekte/demo"
git init -q "$repo"
mkdir -p "$repo/game"
echo '[application]' > "$repo/game/project.godot"
printf '/builds/\n/review/\n/out/\n' > "$repo/.gitignore"
git -C "$repo" add .
git -C "$repo" -c user.name=Test -c user.email=test@example.invalid commit -qm base
git -C "$repo" update-ref refs/remotes/origin/main HEAD
for n in 1; do
    git -C "$repo" worktree add -q -b "test$n" "$work/root/Worktrees/demo/tree$n"
done

sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
xcrun swiftc -module-name BudgetTests -module-cache-path "$work/cache" -import-objc-header Sources/System.h \
    "${sources[@]}" Tests/BudgetTests.swift -o "$work/budget-tests"
"$work/budget-tests"
