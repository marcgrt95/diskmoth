#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-stackdesk.XXXXXXXX)
cleanup() { if [[ "$work" == /private/tmp/diskmoth-stackdesk.???????? && ! -L "$work" ]]; then rm -rf "$work"; fi; }
trap cleanup EXIT
export DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/root" DISKMOTH_RUHE=0
mkdir -p "$DISKMOTH_WURZEL" "$work/bin"
xcrun swiftc -module-cache-path "${MODULE_CACHE:-$work/cache}" Sources/StackDialogFocus.swift Tests/StackDialogFocusTests.swift -o "$work/bin/focus"
"$work/bin/focus"
sources=()
for file in Sources/*.swift; do if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi; done
xcrun swiftc -module-name StackDeskTests -module-cache-path "${MODULE_CACHE:-$work/cache}" -import-objc-header Sources/System.h \
    "${sources[@]}" Tests/StackDeskTests.swift -o "$work/bin/test"
"$work/bin/test"
