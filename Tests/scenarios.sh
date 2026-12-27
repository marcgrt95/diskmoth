#!/bin/bash
set -euo pipefail
[[ $# == 3 && "$2" == --release && "$3" =~ ^(3\.[0-3]|4\.[012]|5\.0)$ && -x "$1" ]] || exit 2
umask 077
trial=$(mktemp -d /private/tmp/diskmoth-fixtures.XXXXXXXX)
trap 'rm -rf "$trial"' EXIT
export DISKMOTH_HOME="$trial/history" DISKMOTH_WURZEL="$trial/tree" PYTHONDONTWRITEBYTECODE=1
mkdir "$DISKMOTH_HOME" "$DISKMOTH_WURZEL"
repo="$DISKMOTH_WURZEL/Documents/Code-Projekte/demo"
git init -q "$repo"
git -C "$repo" -c user.email=test@example.invalid -c user.name=Test commit -qm base --allow-empty
for repoName in a b restart legacy; do
  repo="$DISKMOTH_WURZEL/Documents/Code-Projekte/$repoName"
  git init -q "$repo"
  git -C "$repo" -c user.email=test@example.invalid -c user.name=Test commit -qm base --allow-empty
done
export DISKMOTH_RUHE=0
printf 'review/\n' >"$repo/.gitignore"
printf '%s\n' 'echo "TAP version 13"' >"$repo/test.sh"
git -C "$repo" add test.sh .gitignore
git -C "$repo" -c user.email=test@example.invalid -c user.name=Test commit -qm source
git -C "$DISKMOTH_WURZEL/Documents/Code-Projekte/demo" worktree add -q -b display "$DISKMOTH_WURZEL/Worktrees/demo/display"
if [[ "$3" > 3.1 ]]; then
  for w in first-reader second-reader; do
    git -C "$DISKMOTH_WURZEL/Documents/Code-Projekte/demo" worktree add -q -b "$w" "$DISKMOTH_WURZEL/Worktrees/demo/$w"
  done
fi
sources=()
for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
xcrun swiftc -j 5 -import-objc-header Sources/System.h "${sources[@]}" Tests/ScenarioTests.swift Tests/PreventionTests.swift -o "$trial/scenarios"
"$trial/scenarios" "$3"
python3 Tests/scenarios.py "$1" "$3"
if [[ "$3" > 3.1 ]]; then python3 Tests/prevention.py "$1"; fi
