#!/bin/bash
# Packages of a stack · seal, run, journal and approval. Own folders below /private/tmp only.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=.build/stack-test
cache="${DISKMOTH_MODULE_CACHE:-.build/module-cache}"
mkdir -p "$dir"
sources=()
for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
xcrun swiftc -j 4 -module-cache-path "$cache" -import-objc-header Sources/System.h "${sources[@]}" Tests/StackTests.swift -o "$dir/stack"
[[ "${1:-}" == build ]] || python3 -B Tests/stapel.py "$dir/stack" "$@"
