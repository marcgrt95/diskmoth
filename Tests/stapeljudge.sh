#!/bin/bash
# Attacks on the proofs. The number of attacks that got through has to be zero.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=.build/stack-judge-test
cache="${DISKMOTH_MODULE_CACHE:-.build/module-cache}"
mkdir -p "$dir"
sources=()
for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
xcrun swiftc -j 4 -module-cache-path "$cache" -import-objc-header Sources/System.h "${sources[@]}" Tests/StackJudgeTests.swift -o "$dir/judge"
python3 -B Tests/stapeljudge.py "$dir/judge"
