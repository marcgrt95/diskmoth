#!/bin/bash
set -euo pipefail
binary="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-analysis.XXXXXXXX)
cleanup() {
    if [[ "$work" == /private/tmp/diskmoth-analysis.???????? && ! -L "$work" && "$(cd "$work" && pwd -P)" == "$work" ]]; then
        rm -rf "$work"
    fi
}
trap cleanup EXIT
export DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/root" DISKMOTH_RUHE=0
mkdir -p "$DISKMOTH_WURZEL/tmp/test"
repo="$work/root/Documents/Code-Projekte/demo"
git init -q "$repo"
echo 'all: out/App.app # private_marker' > "$repo/Makefile"
echo 'out/App.app # private_marker' > "$repo/.env"
git -C "$repo" add Makefile .env
git -C "$repo" -c user.name=Test -c user.email=test@example.invalid commit -qm base
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
xcrun swiftc -module-name AnalysisTests -module-cache-path "$work/cache" -import-objc-header Sources/System.h \
    "${sources[@]}" Tests/AnalysisTests.swift -o "$work/agent"
"$work/agent"
python3 -B Tests/analysis.py "$binary"
