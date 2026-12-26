#!/bin/bash
set -euo pipefail
binary="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-agent.XXXXXXXX)
cleanup() {
    if [[ "$work" == /private/tmp/diskmoth-agent.???????? && ! -L "$work" && "$(cd "$work" && pwd -P)" == "$work" ]]; then
        rm -rf "$work"
    fi
}
trap cleanup EXIT
export DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/root" DISKMOTH_RUHE=0
mkdir -p "$DISKMOTH_WURZEL/tmp/test"
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
xcrun swiftc -module-name AgentTests -module-cache-path "$work/cache" -import-objc-header Sources/System.h \
    "${sources[@]}" Tests/AgentTests.swift -o "$work/agent"
"$work/agent"
python3 -B Tests/agent.py "$binary"
