#!/bin/bash
set -euo pipefail
binary="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-sessions.XXXXXXXX)
cleanup() {
    if [[ "$work" == /private/tmp/diskmoth-sessions.???????? && ! -L "$work" && "$(cd "$work" && pwd -P)" == "$work" ]]; then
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
for n in {1..9}; do
    git -C "$repo" worktree add -q -b "test$n" "$work/root/Worktrees/demo/tree$n"
done

sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
xcrun swiftc -module-name SessionTests -module-cache-path "$work/cache" -import-objc-header Sources/System.h \
    "${sources[@]}" Tests/SessionTests.swift -o "$work/session-tests"
"$work/session-tests"
python3 -B Tests/sessions.py "$binary"
