#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
build_dir="${1:-$PWD/.build}"
mkdir -p "$build_dir"
build_dir="$(cd "$build_dir" && pwd -P)"
app="$build_dir/DiskMoth.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
/bin/cp Resources/Info.plist "$app/Contents/Info.plist"
/bin/cp Resources/English.json Resources/index.html Resources/style.css Resources/panel.js Resources/AppIcon.icns Resources/MenuBarTemplate.png Resources/MenuBarTemplate@2x.png "$app/Contents/Resources/"
if [[ "${OTHER_SWIFT_FLAGS:-} ${OTHER_CFLAGS:-} ${CFLAGS:-} ${SWIFTFLAGS:-}" == *SP_*CLONE* ]]; then
    echo "Entferne die Testoptionen, bevor du die App baust." >&2
    exit 2
fi
minimum="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"
binary="$app/Contents/MacOS/DiskMoth"
compile() {
  /usr/bin/xcrun swiftc -target "$1-apple-macosx$minimum" -j 4 -O -module-cache-path "$build_dir/module-cache-$1" \
    -import-objc-header Sources/System.h Sources/*.swift -o "$2"
}
if [[ "${2:-}" == "--universal" ]]; then
  for cpu in arm64 x86_64; do compile "$cpu" "$build_dir/DiskMoth-$cpu"; done
  xcrun lipo -create "$build_dir/DiskMoth-arm64" "$build_dir/DiskMoth-x86_64" -output "$binary"
  case "$(xcrun lipo -archs "$binary")" in
    "arm64 x86_64"|"x86_64 arm64") ;;
    *) echo "Missing Universal slice" >&2; exit 1 ;;
  esac
elif [[ -z "${2:-}" ]]; then
  compile "$(uname -m)" "$binary"
else
  echo "Usage: ./build.sh [output-directory] [--universal]" >&2
  exit 2
fi
signing_identity="${DISKMOTH_SIGNING_IDENTITY:--}"
timestamp=--timestamp=none
if [[ "$signing_identity" != "-" ]]; then timestamp=--timestamp; fi
if ! /usr/bin/codesign --force --options runtime "$timestamp" --sign "$signing_identity" "$app"; then
  echo "DiskMoth konnte die App nicht signieren. Prüfe die Ausgabe von codesign." >&2
  exit 1
fi
if ! /usr/bin/codesign --verify --strict "$app"; then
  echo "Die Signatur der App ist ungültig. Prüfe die Ausgabe von codesign." >&2
  exit 1
fi
printf '%s\n' "$app"
