#!/bin/bash
# Own space of a stack against the space that really comes back. Artificial files in an own APFS volume.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/diskmoth-groessen.XXXXXXXX)
mount="$work/volume"
cleanup() {
  for _ in 1 2 3 4 5; do hdiutil detach -quiet "$mount" 2>/dev/null && break; [[ -d "$mount/root" ]] || break; sleep 1; done
  if [[ "$work" == /private/tmp/diskmoth-groessen.???????? && ! -L "$work" && ! -d "$mount/root" ]]; then rm -rf "$work"; fi
}
trap cleanup EXIT
sources=()
for f in Sources/*.swift; do [[ "$f" == Sources/main.swift ]] || sources+=("$f"); done
xcrun swiftc -j 4 -module-cache-path "${DISKMOTH_MODULE_CACHE:-$work/cache}" -import-objc-header Sources/System.h "${sources[@]}" Tests/SizeTests.swift -o "$work/sizes"
hdiutil create -quiet -type SPARSE -fs APFS -size 4g -volname Groessen "$work/disk"
hdiutil attach -quiet -nobrowse -owners on -mountpoint "$mount" "$work/disk.sparseimage"
mkdir "$mount/root" "$mount/history"
DISKMOTH_HOME="$mount/history" DISKMOTH_WURZEL="$mount/root" "$work/sizes"
