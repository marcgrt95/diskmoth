#!/bin/bash
set -euo pipefail
binary=$1
work=$(mktemp -d /private/tmp/diskmoth-discovery.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
root="$work/root"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$root" DISKMOTH_RUHE=0
repo="$root/Documents/Code-Projekte/demo"
tree="$root/.codex/worktrees/first/demo"
second="$root/Worktrees/demo/second"
web="$second/apps/web"
swift="$repo/.build/test/module-cache"
browser="$root/Library/Caches/ms-playwright/chromium-1234"
jest="$root/tmp/jest_$(node -p 'process.getuid().toString(36)')"
digest=0123456789abcdef0123456789abcdef
mkdir -p "$repo/game" "$repo/assets" "$swift" "$browser" "$jest" "$repo/apps/web"
dd if=/dev/urandom of="$work/data" bs=1m count=34 2>/dev/null
git init -q "$repo"
printf 'node_modules/\n.next/\n.build/\nreview/\nbuilds/\n' > "$repo/.gitignore"
touch "$repo/build.sh" "$repo/game/project.godot" "$repo/apps/web/package.json" "$repo/apps/web/package-lock.json"
cp -c "$work/data" "$repo/game/demo.bin"
cp -c "$work/data" "$repo/assets/demo.bin"
git -C "$repo" add .
git -C "$repo" -c user.name=Test -c user.email=test@example.invalid commit -qm base
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" worktree add -q -b first "$tree"
git -C "$repo" worktree add -q -b second "$second"
mkdir -p "$web/node_modules/example" "$web/.next" "$tree/review/run" "$tree/builds/sub/Demo.app"
touch "$web/node_modules/example/package.json" "$browser/INSTALLATION_COMPLETE"
for dest in "$web/node_modules/example/code.js" "$web/.next/output.js" "$browser/file.bin" \
    "$swift/Module.pcm" "$jest/perf-cache-$digest-$digest" "$tree/review/run/test.pck" \
    "$tree/builds/demo.ZIP" "$tree/builds/sub/Demo.app/unknown.bin"; do
    cp -c "$work/data" "$dest"
done
mkdir -p "$root/unsorted"
cp -c "$work/data" "$root/unsorted/data.bin"
"$binary" erfassen >/dev/null
python3 -B - "$binary" "$tree" "$web" "$browser" "$swift" "$jest" <<'PY'
import sys,os,subprocess,json,pathlib
binary,tree,web,browser,swift,jest=sys.argv[1:]
def run(*args):
    return json.loads(subprocess.check_output([binary,*args,"--json"]))
def check(path):
    return run("loeschpruefung",path)
a=run("assistent")
options={o["path"] for o in a["cleanup"]["options"]}
assert options=={web+"/node_modules",web+"/.next",swift,jest},options
kinds={x['kind'] for x in a['manualFindings']}
assert {"git-copy","browser-version","export-file"} <= kinds,kinds
advice=run("empfehlungen")
rows={m["path"]:g["kind"] for g in advice["measures"]+advice["protected"] for m in g["members"]}
for path,kind in [(browser,"browser-version"),(tree+"/game","git-copy"),(tree+"/assets","git-copy"),
                  (tree+"/review/run/test.pck","export-file"),(tree+"/builds/demo.ZIP","export-file"),
                  (tree+"/builds/sub/Demo.app","test-output")]:
    assert rows.get(path)==kind,(path,rows)
    item=check(path)
    assert item["kind"]==kind and not item["eligibleForDialog"] and item["reasons"],item
for path in options:
    assert check(path)["eligibleForDialog"],path
    assert run("agent","check","--path",path)["data"]["items"][0]["eligibleForDialog"]
assert not check(tree)["eligibleForDialog"]
# The project can have its own evidence below the scan threshold. Missing
# support for a dialog confers no permission and must not hide a real lock.
small = pathlib.Path(tree)/"review"/"unlisted"
small.mkdir()
file = small/"Tool"
file.write_bytes(b"fixture")
link = small/"link"
link.symlink_to(small)
history = pathlib.Path(os.environ["DISKMOTH_HOME"])
queue=history/"hooks-v3"
queue.mkdir(mode=0o700,exist_ok=True)
gap=queue/"overflow"
gap.write_text("1")
assert check(jest)["eligibleForDialog"] and not check(browser)["eligibleForDialog"]
assert "hook_gap" in run("agent","status")["warnings"]
assert {x["path"] for x in run("assistent")["cleanup"]["options"]}==options
assert gap.exists()
gap.unlink()
# Even a saturated queue must retain known locks without vetoing a different project.
sample = json.dumps(dict(root=web,task="coding",phase="step_begin",ambiguous=True,eventID="demo"))
for i in range(4097):
    envelope=queue/(str(i)+".json")
    envelope.write_text(sample if i==4096 else "{")
    envelope.chmod(0o600)
assert check(jest)["eligibleForDialog"]
assert not check(web+"/node_modules")["eligibleForDialog"]
for i in range(4097): (queue/(str(i)+".json")).unlink()
unruled = history.parent/"root"/"unsorted"
inputs = [str(p) for p in (small,file,link,small/"absent",unruled)]
states = ["not_indexed","file_only","path_unverified","path_unverified","no_rule"]
plain = run("loeschpruefung",*inputs)
assert [c["dialogStatus"] for c in plain] == states,plain
assert all(not c["eligibleForDialog"] and "policy" not in c and c["dialogHint"] for c in plain)
args = [v for path in inputs for v in ("--path",path)]
items = run("agent","check",*args)["data"]["items"]
assert [c["dialogStatus"] for c in items] == states and [c["reasons"] for c in items] == [[s] for s in states],items
sys.path.insert(0,"Tests")
from mcp_client import Client
client = Client("2025-11-25")
try:
    reply = client.call("tools/call",{"name":"storage_check","arguments":{"paths":inputs}})["result"]
    assert json.loads(reply["content"][0]["text"].split(" ",1)[1])["dialogStatus"] == states
    assert [c["dialogStatus"] for c in reply["structuredContent"]["data"]["items"]] == states
finally:
    client.close()
keep = history/"behalten.json"
assert not keep.exists()
keep.write_text(json.dumps([str(small)]))
for path in inputs[:2]:
    held = check(path)
    assert held["dialogStatus"] == "protected" and held["policy"]["reasonCodes"] == ["keep"],held
    assert not held["eligibleForDialog"]
keep.unlink()
assert check(web+"/node_modules")["dialogStatus"] == "dialog"
assert rows.get(str(pathlib.Path(browser).parent))=="container"
assert rows.get(str(pathlib.Path(web).parents[1]))=="container"
assert all(not x.get("command") for g in advice["protected"] for x in g["members"])
assert run("agent","check","--path",browser)["data"]["items"][0]["reasons"] == ["manual_review"]
assert not check(str(pathlib.Path(browser).parent))["eligibleForDialog"]
# Only the referenced tree becomes unavailable, even with its own clean approval conditions.
os.symlink(web+"/.next/output.js",tree+"/uses-output")
subprocess.check_call([binary,"erfassen"],stdout=subprocess.DEVNULL)
assert not check(web+"/.next")["eligibleForDialog"]
assert not run("agent","check","--path",web+"/.next")["data"]["items"][0]["eligibleForDialog"]
assert check(web+"/node_modules")["eligibleForDialog"]
os.unlink(tree+"/uses-output")
subprocess.check_call([binary,"erfassen"],stdout=subprocess.DEVNULL)
assert check(web+"/.next")["eligibleForDialog"]
with open(web+"/node_modules/example/code.js","ab") as f: f.write(b"changed")
assert not check(web+"/node_modules")["eligibleForDialog"]
assert not run("agent","check","--path",web+"/node_modules")["data"]["items"][0]["eligibleForDialog"]
for path in [swift+"/original.mov",jest+"/notes.txt"]:
    pathlib.Path(path).touch()
    assert not check(str(pathlib.Path(path).parent))["eligibleForDialog"]
pathlib.Path(os.environ["DISKMOTH_HOME"],"empfehlungen.lzfse").unlink()
stale=check(web+"/.next")
assert not stale["eligibleForDialog"] and "refresh_required" in stale["policy"]["reasonCodes"],stale
print("Exakte Dialogauswahl, manuelle Prüffälle, fremde Inhalte und veraltete Belege geprüft.")
PY
