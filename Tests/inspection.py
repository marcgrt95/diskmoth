"""Full scans of synthetic worktrees only. No user Git config, project or model data."""
import json, os, sys, time, subprocess, pathlib, sqlite3
from mcp_client import Client
binary = sys.argv[1]
root = pathlib.Path(os.environ["DISKMOTH_WURZEL"])
history = pathlib.Path(os.environ["DISKMOTH_HOME"])
assert root.parent == history.parent and str(root.resolve()).startswith("/private/tmp/diskmoth-inspection.")
a = root/"Worktrees/demo/feature"
b = root/"Documents/Code-Projekte/consumer"
secret = "DO_NOT_RECORD_FIXTURE_TOKEN"
def put(path,data=b"x",aged=True):
    path.parent.mkdir(parents=True,exist_ok=True)
    path.write_bytes(data)
    if aged:
        old=time.time()-41*86400
        os.utime(path,(old,old))
    return path

def agent(*args,code=0):
    p = subprocess.run([binary,"agent",*args,"--json"],capture_output=True,timeout=60)
    assert p.returncode==code,(p.stdout[:400],p.stderr[:400])
    assert secret.encode() not in p.stdout
    return json.loads(p.stdout)["data" if not code else "error"]

def scan():
    subprocess.check_call([binary,"erfassen"],timeout=90)

def item(path,*args):
    data=agent("leftovers","--path",str(path),*args)
    assert data["items"],(path,data)
    return data["items"][0]

def stress():
    # Deliberately exceed the saved group limit. A duplicate export is
    # large enough to catch comparisons that load only the first 64 MiB.
    allocated=0
    for i in range(8300):
        p=put(a/"checks"/str(i)/"tmp/depth/more/__pycache__/output.bin",b"a"*4096)
        allocated+=p.stat().st_blocks*512
    builds=a/"builds"
    builds.mkdir()
    large,peer=builds/"one.zip",builds/"two.zip"
    with large.open("wb") as stream:
        for _ in range(66):
            stream.write(os.urandom(1024*1024))
    subprocess.check_call(["/bin/cp","-c",large,peer])
    allocated+=sum(p.stat().st_blocks*512 for p in (large,peer))
    scan()
    data=agent("leftovers","--state","all","--limit","1")
    s=data["summary"]
    assert s["indexedBytes"]+s["omittedBytes"]==allocated,s
    assert s["omittedFiles"]==110 and data["total"]==8192,s
    def compare():
        return agent("leftovers","--path",str(large),"--compare")["comparison"]
    proof=compare()
    assert proof["count"]==1 and not proof["limited"],proof
    with peer.open("r+b") as stream:
        stream.seek(-1,os.SEEK_END)
        byte=stream.read(1)[0]
        stream.seek(-1,os.SEEK_END)
        stream.write(bytes([byte ^ 1]))
    scan()
    trace=item(large)["trace"]
    assert trace["observations"]==2 and trace["comparison"]=="unchanged",trace
    assert item(peer)["trace"]["comparison"]=="changed"
    assert agent("leftovers","--focus","new","--limit","1")["total"]==0
    proof=compare()
    assert proof["checked"]==1 and not proof["limited"] and proof["count"]==0,proof
    print("8.302 Gruppen, vollständige Blockbilanz und Vergleich bis zum letzten Byte geprüft.")

if os.environ.get("DISKMOTH_TEST_LAST")=="1":
    stress()
    sys.exit(0)

def git(p,*args):
    subprocess.check_call(["git","-C",p,*args])

for p in [a,b]:
    put(p/".gitignore",b"/review/\n/builds/\n/sub/**/build/\n")
    put(p/"project.godot")
    put(p/"package.json",b"{}")
    put(p/"dist/source.js")
    git(p,"init","-b","main","-q")
    git(p,"add",".")
    git(p,"-c","user.name=Test","-c","user.email=test@example.invalid","commit","-qm","fixture")
git(a,"update-ref","refs/remotes/origin/main","HEAD")
git(a,"-c","user.name=Test","-c","user.email=test@example.invalid","commit","--allow-empty","-qm","local")
put(b/"pyvenv.cfg")
bad=root/"Documents/Code-Projekte/broken"
put(bad/".git",b"not a git dir")
put(bad/"dist/build.js")
# A project-provided monitor must never run during any inventory query.
trap=put(b/"monitor.sh",b'#!/bin/sh\ntouch "$DISKMOTH_HOME/monitor-ran"\n',False)
trap.chmod(0o700)
package=a/"sub/node_modules/library"
dep=put(package/"dep.js")
store=root/"Library/pnpm/store/fixture"
store.mkdir(parents=True)
os.link(dep,store/"dep.js")
cache = a/"sub/deep/more/build"
put(cache/"a.bin",b"abc")
shared = a/"sub/two/build"
put(shared/"content.bin")
os.symlink(os.path.relpath(shared,b),b/"linked")
put(a/"custom/python312/pyvenv.cfg")
put(a/"custom/python312/bin/python")
put(a/"review/tmp/blob.crdownload",b"c"*300000)
put(a/"unused/.venv/pyvenv.cfg")
put(a/"unused/.venv/local/lib")
link = put(a/"scratch/link.bin")
(b/"scratch").mkdir()
os.link(link,b/"scratch/link.bin")
put(root/"tmp/unrelated/build/no")
put(root/"tmp/projectCopy/project.godot")
put(root/"tmp/projectCopy/src/main.gd")
put(root/"tmp/projectCopy/builds/file")
put(root/"Downloads/Private/file.txt")
model = root/".cache/huggingface/hub/models--local--test"
put(model/"blobs/model.safetensors")
put(b/"pyproject.toml",('name = "local/test" # '+secret).encode())
git(b,"add","pyproject.toml")
git(b,"-c","user.name=Test","-c","user.email=test@example.invalid","commit","-qm","manifest")
playwright=root/"Library/Caches/ms-playwright"
for name in ["chromium-999","chromium-1002","chromium_headless_shell-1210","firefox-1088","firefox-9999-beta"]:
    put(playwright/name/"file")
gradle=root/".gradle/wrapper/dists"
for name in ["gradle-8.9-bin","gradle-8.10-bin","gradle-9.0-all"]:
    put(gradle/name/"wrapper")
xcode=root/"Library/Developer/Xcode/DerivedData"
for name in ["demo","noproject"]:
    put(xcode/(name+"-"+"a"*28)/"Build/output")
payload = os.urandom(320000)
one = put(a/"builds/build1.zip",payload)
two = put(b/"builds/build2.zip",payload)
third = put(a/"builds/third.zip",os.urandom(len(payload)))
put(a/"private/.env.personal/build/secret.zip",payload)
put(a/"review/keys/private.key",b"private")
put(b/"review/backup/other.zip",payload)
put(a/"review/signing/file.zip",payload)

def measured(project,output,status=0):
    script='import pathlib,sys;p=pathlib.Path(sys.argv[1]);p.mkdir(parents=True);(p/"check.log").write_text("TAP version 13\\n");sys.exit(int(sys.argv[2]))'
    p=subprocess.run([binary,"messen","--json","--client","codex","--task","ui","--variant","local",
        "--pfad",str(output),"--","python3","-c",script,str(output),str(status),secret],cwd=project,capture_output=True,timeout=60)
    assert p.returncode==status,(p.stdout[:200],p.stderr[:260])
    assert secret.encode() not in p.stdout
    report=json.loads(p.stdout)["data"]
    assert report["budget"]["state"]=="no_forecast"
    assert report["outputCheck"]["grantsDeletion"] is False
    if status:
        assert report["outputCheck"]["unreportedCount"]==1

old=a/"review/proof1"
new=a/"review/proof2"
broken=b/"review/failed"
measured(a,old)
time.sleep(1.05)
measured(a,new)
measured(b,broken,2)
git(b,"config","core.fsmonitor",str(trap))
for video in ["review/run-a/probe/"+secret+".AVI","review/run-b/Original Media/a.mp4","camera.mov",
              "review/run-c/x.fcpbundle/a.mov","review/run-d/release.mp4","review/loose.mp4"]:
    put(a/video)
# Private subtrees (Original Media, Final Cut) stay opaque.
logs=root/".codex/sessions/2026/01"
plain=put(logs/("rollout-"+secret+".jsonl"),b"x"*4096)
put(logs/"rollout-packed.zst",b"x"*4096)
put(root/".codex/archived_sessions/rollout-old.jsonl.zst",b"x"*4096)
put(root/".claude/projects/demo"/(secret+".jsonl"),b"{}",False)
put(root/".claude/projects/demo/note.pdf",b"x"*4096)
os.symlink(plain,logs/"linked.jsonl")
scan()
assert not (history/"monitor-ran").exists()
git(b,"config","--unset","core.fsmonitor")
quality=agent("quality")
assert quality["gitProgress"]["pending"]>=1 and quality["gitProgress"]["checked"]>0
storage=quality["sessionStorage"]
codex,claude=storage["codex"],storage["claude"]
assert codex["files"]==3 and codex["compressedFiles"]==2 and codex["olderPlainFiles"]==1,storage
assert codex["olderPlainBytes"]==plain.stat().st_blocks*512
assert claude["files"]==1 and not claude["olderPlainFiles"] and claude["otherBytes"]>0
assert not any(x["largest"] for x in storage.values())
v=agent("quality")["videos"]
assert v["possibleTests"]==1 and v["otherVideos"]==3,v
assert v["possibleTestBytes"]>0 and v["otherVideoBytes"]>0
with sqlite3.connect(history/"agent/state.sqlite") as db:
    assert secret not in "\n".join(db.iterdump())
    assert db.execute("SELECT DISTINCT label from measured_tools").fetchall()==[("python3",)]
page=agent("leftovers","--state","all","--limit","50")
rows=page["items"]
assert len(rows)==page["total"],page["total"]
assert all("trace" not in r for r in rows)
assert "unrelated" not in str(rows) and "env.personal" not in str(rows) and "private.key" not in str(rows)
by={(r["kind"],r["path"]):r for r in rows}
assert by["protected",str(a)]["videos"]==v and by["protected",str(a)]["state"]=="protected"
assert ("environment",str(a/"custom/python312")) in by
assert ("model",str(model)) in by
assert ("partial",str(a/"review/tmp/blob.crdownload")) in by
assert any(r["kind"]=="copy" and r["state"]=="protected" for r in rows)
assert by["compiled",str(shared)]["reason"]=="reference",by["compiled",str(shared)]
assert item(shared)["trace"]["references"][0]["project"]=="consumer"
assert item(a/"dist")["reason"]=="versioned"
assert item(cache)["trace"]["git"]=="ignored",item(cache)
assert item(cache)["trace"]["comparison"]=="baseline"
assert item(old)["trace"]["origin"]["command"]=="python3",item(old)
assert item(old)["trace"]["origin"]["registration"]=="manifest_matches",item(old)
assert item(old)["trace"]["origin"]["newerRun"]==item(new)["trace"]["origin"]["runID"]
assert item(old)["trace"]["origin"]["main"]=="reachable"
assert item(broken)["trace"]["origin"]["outcome"]=="failed",item(broken)
assert item(broken)["trace"]["origin"]["evidence"]=="appeared"
assert agent("explain","--path",str(old))["leftovers"][0]["trace"]==item(old)["trace"]
assert all(not r["eligibleForDialog"] for r in agent("check","--path",str(shared),"--path",str(old))["items"])
result=agent("leftovers","--path",str(model),"--inspect-config")["configReferences"]
assert result["hits"]==[dict(project="consumer",file="pyproject.toml",line=1,worktree=None)],result
compare=agent("leftovers","--path",str(one),"--compare")["comparison"]
assert compare["identical"]==[str(two)] and compare["checked"]==2,compare
for option in ["--inspect-config","--compare"]:
    agent("leftovers",option,code=2)
agent("leftovers","--path",str(cache),"--compare",code=2)
agent("leftovers","--focus","delete",code=2)
assert agent("leftovers","--focus","versions")["total"]==2
assert item(gradle/"gradle-8.9-bin")["trace"]["newerVersion"]=="8.10"
assert item(playwright/"chromium-999")["trace"]["newerVersion"]=="1002"
missing=agent("leftovers","--focus","unmatched")
assert missing["total"]==1 and "noproject" in missing["items"][0]["path"],missing
for focus in ("shared","unknown","superseded","failed","similar","temporary","missing-inputs"):
    result=agent("leftovers","--focus",focus)
    assert result["total"]>0,focus
assert any(r["finding"]=="hardlink" and r["kind"]=="scratch" for r in agent("leftovers","--focus","shared")["items"])
assert item(b/"dist")["reason"]=="versioned"
assert item(bad/"dist")["reason"]=="git_pending" and page["summary"]["inspectionLimited"]
assert any(r.get("finding")=="hardlink" and r["reason"]!="reference" and r["kind"] in ("packages","tool-cache") for r in rows)
assert not agent("leftovers","--focus","new")["total"]
before=item(old)["trace"]
saved=agent("leftovers","--state","all","--limit","2")["nextPage"]
put(cache/"a.bin",b"xyz")
put(old/"check.log",b"TAP version 13\n# changed",False)
fresh=a/"sub/fresh/build"
put(fresh/"new.bin")
put(two,payload)
stale=agent("leftovers","--path",str(one),"--compare")["comparison"]
assert stale["count"]==0 and stale["limited"] and stale["checked"]==1,stale
assert agent("leftovers","--path",str(two),"--compare")["comparison"]["state"]=="unavailable"
two.unlink()
os.symlink(third,two)
scan()
agent("leftovers","--state","all","--limit","2","--page",saved,code=4)
changed=item(cache)["trace"]
assert changed["comparison"]=="changed" and changed["deltaBytes"]==0 and changed["observations"]==2,changed
assert item(shared)["trace"]["comparison"]=="unchanged"
assert item(fresh)["trace"]["comparison"]=="first_observation"
assert item(old)["trace"]["origin"]["registration"]=="replaced_or_changed"
assert item(old)["trace"]["changedAfterRun"]
assert agent("leftovers","--path",str(one),"--compare")["comparison"]["count"]==0
for version in ["2025-11-25","2025-06-18"]:
    c=Client(version)
    for focus in ("new","changed","shared","failed","sampled","concurrent"):
        assert c.tool("leftovers",dict(focus=focus,limit=1))==agent("leftovers","--focus",focus,"--limit","1")
    assert c.tool("quality",{})["sessionStorage"]==agent("quality")["sessionStorage"]
    inbox=c.tool("inbox",dict(limit=1))
    assert inbox["daily"]["confirmationRequired"] and inbox["keepBuilds"]==2
    assert inbox["daily"]==agent("inbox","--limit","1")["daily"]
    assert c.tool("leftovers",dict(path=str(model),inspectConfig=True))["configReferences"]["hits"]
    assert c.tool("leftovers",dict(focus="remove"),True)["code"]=="invalid_arguments"
    c.close()
assert (a/"private/.env.personal/build/secret.zip").read_bytes()==payload
assert (a/"review/keys/private.key").read_bytes()==b"private"
# A normal hook names only the repository. A different client can hold a
# writable file in the same interval. Keep the two signals independent.
hook=Client("2025-11-25")
try:
    session=hook.tool("session_start",dict(root=str(b),client="claude",task="test",requestID="hook-probe"))
    observed=b/"deep/local/build"
    target=put(observed/"probe.bin",b"fixture",False)
    put(b/"deep/elsewhere/build/probe.bin",b"unrelated",False)
    put(observed/"sensitive.key",b"secret",False)
    time.sleep(1.05)
    when=int(time.time())
    pulses=[dict(at=when,elapsed=15,free=100,writers=[
        dict(pid=42,app="Codex",process=secret,written=67108864,paths=[str(target)]),
        dict(pid=43,app="Claude",process=secret,written=67108864,paths=[str(observed/"sensitive.key")])])]
    script="""import Foundation
let input = FileHandle.standardInput.readDataToEndOfFile()
let data = try (input as NSData).compressed(using:.lzfse)
FileHandle.standardOutput.write(data as Data)"""
    packed=subprocess.check_output(["xcrun","swift","-module-cache-path",str(root.parent/"modules"),"-e",script],
                                   input=json.dumps(pulses).encode(),timeout=90)
    (history/"timeline.lzfse").write_bytes(packed)
    scan()
    sampled=agent("leftovers","--focus","sampled")
    assert sampled["total"]==1 and sampled["summary"]["sampled"]==1,sampled
    assert sampled["items"][0]["lastWritableOpen"]==dict(app="Codex",at=when)
    assert sampled["items"][0]["path"]==str(observed)
    trace=item(observed)["trace"]
    assert trace["writeSamples"]==[dict(app="Codex",at=when)]
    assert trace["origin"]["relation"]=="time_only" and trace["origin"]["client"]=="claude",trace
    assert agent("leftovers","--focus","concurrent")["total"]>=2
    assert hook.tool("leftovers",dict(focus="sampled"))==sampled
    assert not agent("check","--path",str(observed))["items"][0]["eligibleForDialog"]
    hook.tool("session_finish",dict(id=session["sessionID"],outcome="succeeded"))
finally:
    hook.close()
print("Herkunft, Nachfolger, Ausgabeänderung, Git, Verweise, Arbeitskopien, Modelle, Exportvergleich, Stichproben und MCP geprüft.")
