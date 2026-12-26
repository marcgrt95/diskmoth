#!/bin/bash
# Reset of simulated devices, only in a set that this test creates and removes. Needs Xcode with an iOS runtime.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-simulator.XXXXXXXX)
devices="$work/root/Library/Developer/CoreSimulator/Devices"
cleanup() {
  [[ "$work" == /private/tmp/diskmoth-simulator.???????? && ! -L "$work" ]] || return
  if [[ -d "$devices" ]]; then xcrun simctl --set "$devices" shutdown all 2>/dev/null || true; xcrun simctl --set "$devices" delete all 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
sources=()
for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
xcrun swiftc -j 4 -module-cache-path "${DISKMOTH_MODULE_CACHE:-$work/cache}" -import-objc-header Sources/System.h "${sources[@]}" Tests/SimulatorTests.swift -o "$work/simulator"
mkdir -p "$devices"
DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/root" DISKMOTH_RUHE=0 "$work/simulator"
