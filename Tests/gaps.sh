#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-gaps.XXXXXX)
trap 'rm -rf "$work"' EXIT
export DISKMOTH_HOME="$work/verlauf" DISKMOTH_WURZEL="$work/wurzel"
mkdir -p "$DISKMOTH_WURZEL"
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
xcrun swiftc -j 4 -module-cache-path "$work/module-cache" -import-objc-header Sources/System.h \
    "${sources[@]}" Tests/Gaps.swift -o "$work/pruefung"
"$work/pruefung"
