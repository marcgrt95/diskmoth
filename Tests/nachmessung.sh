#!/bin/bash
# Verfolgt einen neuen Ordner mit dem echten Dateiwächter und prüft Teilmessungen mit festen APFS-Werten.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-nachmessung.XXXXXX)
trap 'rm -rf "$work"' EXIT
export DISKMOTH_HOME="$work/verlauf" DISKMOTH_WURZEL="$work/wurzel"
mkdir -p "$DISKMOTH_WURZEL"
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
xcrun swiftc -module-cache-path "$work/module-cache" -import-objc-header Sources/System.h \
    "${sources[@]}" Tests/Nachmessung.swift -o "$work/pruefung"
"$work/pruefung"
