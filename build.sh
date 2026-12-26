#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
build_dir="${1:-$PWD/.build}"
mkdir -p "$build_dir"
build_dir="$(cd "$build_dir" && pwd -P)"
app="$build_dir/DiskMoth.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
/bin/cp Resources/Info.plist "$app/Contents/Info.plist"
/bin/cp Resources/index.html Resources/style.css Resources/panel.js Resources/AppIcon.icns Resources/MenuBarTemplate.png Resources/MenuBarTemplate@2x.png "$app/Contents/Resources/"
if [[ "${OTHER_SWIFT_FLAGS:-} ${OTHER_CFLAGS:-} ${CFLAGS:-} ${SWIFTFLAGS:-}" == *SP_*CLONE* ]]; then
    echo "Entferne die Testoptionen, bevor du die App baust." >&2
    exit 2
fi
minimum="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"
/usr/bin/xcrun swiftc -target "$(/usr/bin/uname -m)-apple-macosx$minimum" -j 4 -O -module-cache-path "$build_dir/module-cache" \
  -import-objc-header Sources/System.h Sources/*.swift -o "$app/Contents/MacOS/DiskMoth"
signing_identity="${DISKMOTH_SIGNING_IDENTITY:--}"
if ! /usr/bin/codesign --force --options runtime --timestamp=none --sign "$signing_identity" "$app"; then
  echo "DiskMoth konnte die App nicht signieren. Prüfe die Ausgabe von codesign." >&2
  exit 1
fi
if ! /usr/bin/codesign --verify --strict "$app"; then
  echo "Die Signatur der App ist ungültig. Prüfe die Ausgabe von codesign." >&2
  exit 1
fi
printf '%s\n' "$app"
