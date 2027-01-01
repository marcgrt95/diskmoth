#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/dm-panel-io.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
export DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/tree"
mkdir -p "$DISKMOTH_WURZEL"
files=()
for f in Sources/*.swift; do [[ $f == */main.swift ]] || files+=("$f"); done
cp Sources/System.h "$work/probe.h"
printf '\nint install_panel_probe(void);\nuint64_t panel_bytes(void);\n' >> "$work/probe.h"
xcrun clang -c Tests/PanelIO.c -o "$work/io.o"
xcrun swiftc -j 4 -module-cache-path "$work/cache" -import-objc-header "$work/probe.h" \
    "${files[@]}" Tests/HealthFixture.swift Tests/PanelIO.swift "$work/io.o" -o "$work/check"
"$work/check"
