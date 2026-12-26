#!/bin/bash
# What the finder derives from a scan: growth, names, simulators, file states of clients, origin. Own folders only.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=.build/stack-find-test
cache="${DISKMOTH_MODULE_CACHE:-.build/module-cache}"
mkdir -p "$dir"
sources=()
for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
xcrun swiftc -j 4 -module-cache-path "$cache" -import-objc-header Sources/System.h "${sources[@]}" Tests/StackFindTests.swift -o "$dir/find"
work=$(mktemp -d /private/tmp/diskmoth-stapel.XXXXXXXX)
cleanup() { if [[ "$work" == /private/tmp/diskmoth-stapel.???????? && ! -L "$work" ]]; then rm -rf "$work"; fi; }
trap cleanup EXIT
mkdir "$work/root"
DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/root" "$dir/find"
