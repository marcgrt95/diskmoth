#!/bin/bash
set -euo pipefail
binary=$1
fixture=$(mktemp -d)
trap 'chmod 700 "$fixture/secret"; rm -rf "$fixture"' EXIT
mkdir -p "$fixture/Code-Projekte/Demo/.next" "$fixture/secret"
dd if=/dev/urandom of="$fixture/Code-Projekte/Demo/.next/build.dat" bs=1048576 count=20 2>/dev/null
ln "$fixture/Code-Projekte/Demo/.next/build.dat" "$fixture/Code-Projekte/Demo/.next/hardlink"
mkfile -n 8g "$fixture/sparse"
ln -s /System/Volumes/Data "$fixture/outside"
chmod 000 "$fixture/secret"
"$binary" --scan "$fixture" > "$fixture/scan.json"
python3 - "$fixture/scan.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert 20_000_000 <= data['visible'] < 24_000_000, data['visible']
assert 20 * 1024 * 1024 <= data['newBytes'] < 21 * 1024 * 1024, data['newBytes']
assert any(item['group'] == 'Builds und Tests' and item['bytes'] == 20 * 1024 * 1024 for item in data['groups']), data['groups']
assert any(item['path'].endswith('/secret') for item in data['denied']), data['denied']
assert all('/outside/' not in item['path'] for item in data['entries'])
print('Belegte Blöcke, Hardlinks, Sparse-Datei, Symlinks und verweigerter Zugriff geprüft.')
PY
