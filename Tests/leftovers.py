"""A mixed fixture, independent of user history, installed tools and repository data."""
import json, os, sys, time, subprocess, pathlib
from mcp_client import Client
binary = sys.argv[1]
root = pathlib.Path(os.environ["DISKMOTH_WURZEL"])
history = pathlib.Path(os.environ["DISKMOTH_HOME"])
assert root.parent == history.parent and str(root.resolve()).startswith("/private/tmp/diskmoth-leftovers.")
project = root/"Documents/Code-Projekte/demo"
cache = project/"review/run/one/two/probe/.godot/imported"
tree = root/".codex/worktrees/123/second"
web = root/"Worktrees/web/codex/fix"
def put(path,days=40,size=4096):
    path.parent.mkdir(parents=True,exist_ok=True)
    path.write_bytes(os.urandom(size))
    stamp = time.time() - days*86400
    os.utime(path, (stamp,stamp))
    return path

def agent(*args,code=0):
    p = subprocess.run([binary,"agent",*args,"--json"],capture_output=True,timeout=60)
    assert p.returncode==code,(p.stdout[:400],p.stderr[:400])
    return json.loads(p.stdout)["data" if not code else "error"]

def scan():
    subprocess.check_call([binary,"erfassen"],timeout=90)

for i in range(420): put(cache/(str(i)+".ctex"))
put(cache/"secret.mov")
put(cache/"empty.ctex",size=0)
subprocess.check_call(["git","init","-q",project])
put(project/".gitignore").write_text(".godot/\n")
subprocess.check_call(["git","-C",project,"add",".gitignore"])
put(project/".env.dev")
put(project/"src/work.swift")
put(project/"logs/old.log",size=500000)
put(project/"temp/cpu.trace")
put(project/"review/run/test.png")
put(project/"review/run/upload.ZIP",size=512000)
put(project/"reports/run/a.txt",1)
put(project/"reports/run/b.txt")
put(project/"release/ios-derived/Build/Products/simulator/library.a",size=2**20)
put(project/"nested/.pytest_cache/v/cache/list")
put(project/"services/backend/app/__pycache__/api.pyc")
put(project/"services/web/.next/server/inside.js")
put(project/"temp/Original Media/hidden.log")
put(project/"assets/.env.private/session.log")
put(project/"test.fcpbundle/project/build/foo.log")
put(tree/"rust/target/release/app")
put(web/".git")
put(web/"android/app/build/intermediates/cache.bin")
put(root/"Developer/example/.git/config")
put(root/"Developer/example/subdir/.turbo/abc")
put(root/"Developer/no-project/.turbo/must-not-show")
put(root/"Library/Caches/Cypress/13/cache.bin")
put(root/".codex/sessions/2026/secret-session.jsonl")
put(root/"Library/Developer/CoreSimulator/Devices/demo/cache/build/file")
put(root/"Library/Application Support/MobileSync/Backup/demo/build/file")
put(root/"Downloads/Private/target/work")
put(root/"outside/private")
os.symlink(root/"outside",cache/"link")
link = put(project/"other/coverage/shared.bin")
os.link(link,link.with_name("copy.bin"))
scan()
allrows = agent("leftovers","--state","all","--limit","50")
rows = allrows["items"]
assert allrows["total"]==len(rows),allrows["total"]
by = {(r["kind"],r["path"]):r for r in rows}
assert all(k in {r["kind"] for r in rows} for k in ["python","git","protected","web","tool-cache","godot","binary","logs","archive","compiled","other","review","managed"]),by.keys()
assert by["godot",str(cache)]["files"]==420
assert by["godot",str(cache)]["ageDays"]>=40
assert by["compiled",str(web/"android/app/build/intermediates")]["worktree"]=="codex/fix"
assert by["review",str(project/"reports/run")]["state"]=="recent"
assert by["review",str(project/"reports/run")]["oldBytes30"]>0
mixed = agent("leftovers","--state","mixed")
assert mixed["total"] == 1 and mixed["items"][0]["path"]==str(project/"reports/run")
assert mixed["topGroups"][0]["allocatedBytes"]==mixed["matchingBytes"]==mixed["items"][0]["oldBytes30"]
assert mixed["matchingBytes"]<mixed["items"][0]["allocatedBytes"]
assert by["tests",str(link.parent)]["state"]=="protected"
assert allrows["sharedNames"]==1 and allrows["skippedLinks"]>=1
assert allrows["matchingBytes"]==sum(x["allocatedBytes"] for x in rows)==allrows["summary"]["indexedBytes"]
assert allrows["summary"]["reviewCount"]>0,allrows["summary"]
for private in ["hidden.log","secret.mov",".env.","outside/private","test.fcpbundle","secret-session","must-not-show","/Downloads/","MobileSync","CoreSimulator"]:
    assert private not in str(rows),private
unique={}
for folder in [project,tree,web,root/"Developer/example",root/"Library/Caches/Cypress",root/".codex/sessions"]:
    for p in folder.rglob("*"):
        if p.is_file() and not p.is_symlink(): unique[p.stat().st_ino]=p.stat().st_blocks*512
assert sum(unique.values())==allrows["matchingBytes"],(sum(unique.values()),allrows)
priorities = json.loads(subprocess.check_output([binary,"assistent","--top","--json"]))["priorities"]
assert not priorities["grantsDeletion"]
assert 0 < len(priorities["items"]) <= 5, priorities
assert priorities == agent("status")["priorities"] == agent("cleanup")["priorities"]
selected = []
for item in priorities["items"]:
    p = pathlib.Path(item["path"])
    assert item["next"] and "privateBytes" not in item and "candidateId" not in item
    assert not any(p == q or q in p.parents or p in q.parents for q in selected)
    assert not any(x in str(p) for x in ("Original Media","secret.mov",".fcpbundle","CoreSimulator","MobileSync","session.log"))
    selected.append(p)
summary = agent("status")["leftovers"]
assert summary==allrows["summary"]==json.loads(subprocess.check_output([binary,"assistent","--json"]))["leftovers"]
assert agent("leftovers","--path",str(cache))["live"]["git"]=="ignored"
assert agent("explain","--path",str(cache))["leftovers"][0]["kind"]=="godot"
assert agent("check","--path",str(cache))["items"][0]["eligibleForDialog"] is False
assert not agent("leftovers","--days","50")["items"]
assert agent("leftovers","--days","0")["total"]>summary["reviewCount"]
assert agent("leftovers","--project","second","--kind","compiled","--worktree","123")["total"]==1
page = agent("leftovers","--limit","2")
assert len(page["topGroups"])==5 and page["topGroups"][0]["kind"]=="godot"
assert page["topGroups"][0]["allocatedBytes"]==sum(r["allocatedBytes"] for r in rows if r["kind"]=="godot" and r["state"]=="review")
other = agent("leftovers","--limit","2","--page",page["nextPage"])
assert not any(x in page["items"] for x in other["items"])
agent("leftovers","--days","2","--limit","2","--page",page["nextPage"],code=4)
for field,value in [("days","-1"),("days","36501"),("state","delete")]:
    agent("leftovers","--"+field,value,code=2)
for version in ["2025-11-25","2025-06-18"]:
    c=Client(version)
    tools=c.call("tools/list",{})["result"]["tools"]
    schema=next(t["inputSchema"] for t in tools if t["name"]=="storage_leftovers")
    states=schema["properties"]["state"]["enum"]
    assert sorted(states)==["all","mixed","protected","recent","review","selection"]
    for state in states:
        assert c.tool("leftovers",{"state":state,"limit":1})==agent("leftovers","--state",state,"--limit","1")
    assert c.tool("leftovers",{"limit":2})==page
    assert c.tool("leftovers",{"days":True},True)["code"]=="invalid_arguments"
    assert c.tool("leftovers",{"state":"mixed"})==mixed
    c.close()
(history/"behalten.json").write_text(json.dumps([str(cache)]))
protected = agent("leftovers","--path",str(cache))["items"][0]
assert protected["state"]=="protected" and protected["reason"]=="policy",protected
(history/"behalten.json").write_text("[]")
index = history/"projektbestand.lzfse"
saved = index.read_bytes()
index.write_bytes(b"corrupt")
assert agent("leftovers",code=3)["code"]=="inventory_missing"
assert agent("status")["scan"]["to"]==summary["scanAt"]
index.write_bytes(saved)
with (cache/"0.ctex").open("rb") as hold: scan()
assert agent("leftovers","--path",str(cache))["items"][0]["reason"]=="activity"
index.write_bytes(saved)
assert agent("leftovers",code=3)["code"]=="inventory_missing"
# Separate project and tool gaps from unrelated exclusions, even with no visible child.
gaps=[project/"hidden", root/".cache/uv/partial", root/"Downloads/Private"]
for gap in gaps: gap.mkdir(parents=True,exist_ok=True)
(history/"blockiert.json").write_text(json.dumps([dict(path=str(p),since=int(time.time()),reason="fixture") for p in gaps]))
scan()
covered=agent("status")["leftovers"]
assert covered["coverageGaps"]==3 and covered["inventoryGaps"]==2,covered
# Simulate a failed index write. The scan and the evidence must still be readable.
index.unlink()
index.mkdir()
(index/"sentinel").write_text("fixture")
result = subprocess.run([binary,"erfassen"],capture_output=True,timeout=90,check=True)
assert "Projektbestand konnte nicht gespeichert werden" in result.stderr.decode(),result
assert (index/"sentinel").read_text()=="fixture"
assert agent("leftovers",code=3)["code"]=="inventory_missing"
assert agent("status")["scan"]["to"]>=summary["scanAt"]
assert (root/"outside/private").is_file() and (cache/"secret.mov").is_file()
print("Projektbestand, Alter, Schutz, Blockbilanz, Filter, Seiten, zwei MCP-Versionen und Indexwechsel geprüft.")
