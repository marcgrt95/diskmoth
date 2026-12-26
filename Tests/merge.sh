#!/bin/bash
# Merging equal files · engine, journal and approval. Own folders below /private/tmp only.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=.build/merge-test
mkdir -p "$dir"
sources=()
for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
xcrun swiftc -j 4 -module-cache-path .build/module-cache -import-objc-header Sources/System.h "${sources[@]}" Tests/MergeTests.swift -o "$dir/merge"
python3 -B Tests/merge.py "$dir/merge" "$@"
