#!/bin/bash
set -euo pipefail
binary=$1
work=$(mktemp -d /private/tmp/diskmoth-godot.XXXXXX)
trap 'rm -rf "$work"' EXIT
export DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/root" DISKMOTH_RUHE=0
repo="$work/repo"
tree="$work/root/.codex/worktrees/demo/game-test"
git init -q "$repo"
mkdir -p "$repo/game"
echo '[application]' > "$repo/game/project.godot"
printf '/builds/\n/game/.godot/\n/review/\n' > "$repo/.gitignore"
git -C "$repo" add .
git -C "$repo" -c user.name=Test -c user.email=test@example.invalid commit -qm base
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" worktree add -q -b demo "$tree"
cache="$tree/game/.godot/imported"
app="$tree/builds/Demo.app/Contents"
mkdir -p "$cache" "$app/MacOS" "$app/Resources" "$tree/review"
dd if=/dev/urandom of="$work/data" bs=1m count=18 2>/dev/null
cp -c "$work/data" "$cache/demo.png-0123456789abcdef0123456789abcdef.ctex"
touch "$cache/demo.png-0123456789abcdef0123456789abcdef.md5"
cp -c "$work/data" "$tree/review/test.avi"
cp -c "$work/data" "$app/Resources/Demo.pck"
printf GDPC | dd of="$app/Resources/Demo.pck" conv=notrunc 2>/dev/null
touch "$app/MacOS/Demo"
chmod +x "$app/MacOS/Demo"
plutil -create xml1 "$app/Info.plist"
plutil -insert CFBundleExecutable -string Demo "$app/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$app/Info.plist"
"$binary" erfassen >/dev/null
check() {
    "$binary" loeschpruefung --json "$1" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["eligibleForDialog"] == (sys.argv[1]=="yes") and sys.argv[2] in str(d["reasons"]),d' "$2" "$3"
}
check "$tree/builds" yes origin/main
check "$cache" yes origin/main
check "$tree/review" no Videos
"$binary" projekte --stunden 24 --projekt game-test --frisch --json | python3 -c 'import json,sys; p=json.load(sys.stdin); r=p["rows"][0]; assert r["project"]=="game-test" and set(r["locations"][0]["parts"]) >= {"Godot-Importe","Prüfausgaben","Builds"}; assert len(p["options"])==2 and all(not x["path"].endswith("/review") for x in p["options"]); assert any(m["path"].endswith("/review") for m in p["protected"])'
"$binary" loeschpruefung --json "$tree/builds" "$cache" "$tree/review" | python3 -c 'import json,sys; assert [d["eligibleForDialog"] for d in json.load(sys.stdin)] == [True,True,False]'
"$binary" assistent --frisch --json | python3 -c 'import json,sys; d=json.load(sys.stdin)["cleanup"]; assert d["requiresCheck"] and len(d["bundles"]) == 2 and len(d["options"]) == 2 and d["suggestedBytes"] <= d["privateBytes"] <= d["allocatedBytes"],d'
printf '["%s"]' "$tree/builds" > "$DISKMOTH_HOME/behalten.json"
check "$tree/builds" no Behalten
check "$cache" yes origin/main
printf '[]' > "$DISKMOTH_HOME/behalten.json"
git -C "$tree" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm "identical tree"
check "$tree/builds" yes origin/main
echo "new state" >> "$tree/game/project.godot"
git -C "$tree" -c user.name=Test -c user.email=test@example.invalid commit -qam unpublished
check "$cache" no "nicht belegt"
git -C "$tree" update-ref refs/remotes/origin/main HEAD
touch "$app/Resources/Original.mov"
check "$tree/builds" no Zusätzliche
touch "$cache/notizen.txt"
check "$cache" no Unbekannte
touch "$tree/arbeit.txt"
check "$cache" no "lokale Änderungen"
check "$cache" no "Benutzung" 9<"$tree/game/project.godot"
# A copied pointer has no reverse registration in the repository.
shadow="$work/root/.codex/worktrees/shadow/game-test"
mkdir -p "$shadow/builds"
cp "$tree/.git" "$shadow/.git"
echo fixture > "$shadow/builds/probe.bin"
"$binary" erfassen >/dev/null
"$binary" agent leftovers --path "$shadow/builds" --json | python3 -c 'import json,sys; item=json.load(sys.stdin)["data"]["items"][0]; assert item["state"]=="protected" and item["reason"]=="git_pending",item'
echo 'Godot-Exporte, Cache, Videos, Zusatzdateien, Git und offene Dateien geprüft.'
