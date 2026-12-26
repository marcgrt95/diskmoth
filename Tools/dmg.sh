#!/bin/bash
# Package only a clean Universal build. Publication is always a separate step.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-}" in
  --preview) suffix="-preview" ;;
  --release)
    suffix=""
    : "${DISKMOTH_NOTARY_PROFILE:?Set the notarytool keychain profile}"
    : "${DISKMOTH_SIGNING_IDENTITY:?Set the Developer ID Application identity}"
    ;;
  *) echo "Usage: Tools/dmg.sh --preview | --release" >&2; exit 2 ;;
esac
out="$PWD/.build/dist"
mkdir -p "$out"
tmp=$(mktemp -d "$out/package.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]
[[ "$version" == *.*.* ]] || version="$version.0"
name="DiskMoth-$version-universal$suffix.dmg"
stage="$tmp/image"
mkdir "$stage"
./build.sh "$tmp/build" --universal
app="$stage/DiskMoth.app"
ditto "$tmp/build/DiskMoth.app" "$app"
codesign --verify --strict --all-architectures "$app"
python3 -B Tests/language.py "$app/Contents/MacOS/DiskMoth"
if [[ -z "$suffix" ]]; then
  codesign -dv --verbose=4 "$app" 2>&1 | grep '^Authority=Developer ID Application:'
  ditto -c -k --keepParent "$app" "$tmp/submission.zip"
  notarize() {
    xcrun notarytool submit "$1" --keychain-profile "$DISKMOTH_NOTARY_PROFILE" --wait
    xcrun stapler staple "$2"
    xcrun stapler validate "$2"
  }
  notarize "$tmp/submission.zip" "$app"
  spctl --assess --type execute --verbose "$app"
fi
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname DiskMoth -fs HFS+ -format UDZO -srcfolder "$stage" "$tmp/$name"
if [[ -z "$suffix" ]]; then
  codesign --timestamp --sign "$DISKMOTH_SIGNING_IDENTITY" "$tmp/$name"
  notarize "$tmp/$name" "$tmp/$name"
  spctl --assess --type open --context context:primary-signature --verbose "$tmp/$name"
fi
hdiutil verify "$tmp/$name"
mkdir "$tmp/check"
hdiutil attach -nobrowse -readonly -mountpoint "$tmp/check" "$tmp/$name"
trap 'hdiutil detach "$tmp/check" && rm -rf "$tmp"' EXIT
[[ "$(readlink "$tmp/check/Applications")" == /Applications ]]
codesign --verify --strict --all-architectures "$tmp/check/DiskMoth.app"
diff -qr "$app" "$tmp/check/DiskMoth.app"
hdiutil detach "$tmp/check"
trap 'rm -rf "$tmp"' EXIT
mv "$tmp/$name" "$out/$name"
cd "$out"
shasum -a 256 "$name" > "$name.sha256"
shasum -a 256 -c "$name.sha256"
echo "$out/$name"
