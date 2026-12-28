#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-health.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
export DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/tree"
mkdir -p "$DISKMOTH_WURZEL"
sources=()
for f in Sources/*.swift; do
    if [[ "$f" == Sources/AgentStore.swift ]]; then
        cat "$f" Tests/HealthSQLTrace.swift.inc > "$work/AgentStore.swift"
        sources+=("$work/AgentStore.swift")
    elif [[ "$f" != Sources/main.swift ]]; then
        sources+=("$f")
    fi
done
xcrun swiftc -j 4 -module-cache-path "$work/cache" -import-objc-header Sources/System.h \
    "${sources[@]}" Tests/HealthFixture.swift Tests/HealthProbeTests.swift Tests/HealthTests.swift -o "$work/check"
"$work/check"
