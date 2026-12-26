#!/bin/bash
# How a run ended and what follows from it. With an app as argument also the real thing, in a copy of its own.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-ausfall.XXXXXXXX)
cleanup() { if [[ "$work" == /private/tmp/diskmoth-ausfall.???????? && ! -L "$work" ]]; then rm -rf "$work"; fi; }
trap cleanup EXIT
sources=()
for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
xcrun swiftc -j 4 -module-cache-path "${DISKMOTH_MODULE_CACHE:-$work/cache}" -import-objc-header Sources/System.h "${sources[@]}" Tests/OutageTests.swift -o "$work/outage"
mkdir "$work/root"
DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/root" DISKMOTH_RUHE=0 "$work/outage"
[[ $# == 0 ]] || python3 -B Tests/ausfall.py "$1"
