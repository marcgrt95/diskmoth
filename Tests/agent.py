"""Exercise the actual CLI and two independent newline-delimited MCP connections."""
import json
import os
import pathlib
from concurrent.futures import ThreadPoolExecutor
import sqlite3
import subprocess
import sys

binary = sys.argv[1]
folder = pathlib.Path(os.environ["DISKMOTH_HOME"])
root = pathlib.Path(os.environ["DISKMOTH_WURZEL"])
assert folder.parent == root.parent and str(root.resolve()).startswith("/private/tmp/diskmoth-agent.")
path = str(root / "tmp/Äpfel und Öl")


def cli(*args, code=0):
    proc = subprocess.run([binary, "agent", *args, "--json"], capture_output=True, timeout=40)
    assert proc.returncode == code, (proc.returncode, proc.stderr, proc.stdout[:500])
    data = json.loads(proc.stdout)
    assert data["ok"] == (code == 0) and data["v"] == 1
    return data["data"] if data["ok"] else data["error"]


from mcp_client import Client

a, b = Client("2025-11-25"), Client("2025-06-18")
allowed = "providers refresh_provider clones stacks simulators stack_dialog areas reviews resolve resolutions resolution continue receipt incidents health learning quality cleanup leftovers status changes candidates explain check policy refresh job prepare plan dialog result session_start session_heartbeat session_finish sessions register runs run summary investigate duplicates cancel outcomes forecast prevent mission inbox preflight".split()
tools = a.call("tools/list", {})["result"]["tools"]
assert tools == cli("capabilities")["tools"]
assert {x["name"] for x in tools} == {"storage_" + x for x in allowed}
assert all(x["inputSchema"]["additionalProperties"] is False for x in tools)
assert a.call("tools/call", {"name": "storage_delete"})["error"]["code"] == -32602
for raw, error in [(b"{", -32700), (b"x" * (1048576+1), -32600), (b"[]", -32600)]:
    a.p.stdin.write(raw + b"\n")
    a.p.stdin.flush()
    assert a.read()["error"]["code"] == error
assert a.call("ping", {})["result"] == {}
for option in ({"yes": True}, {"confirm": True}, {"command": "ls"}, {"paths": [path]}):
    assert b.tool("dialog", dict(option, id="p"), True)["code"] == "invalid_arguments"
for flag in ("--yes", "--confirm", "--file"):
    cli("dialog", "--id", "p", flag, "true", code=2)
for value in (0, 51, True, 1.5, "12"):
    assert a.tool("candidates", {"limit": value}, True)["code"] == "invalid_arguments"
assert cli("check", "--path", "/a/../b", code=2)["code"] == "invalid_arguments"
assert a.tool("refresh", fail=True)["code"] == cli("refresh", code=3)["code"] == "app_unavailable"
status = cli("status")
assert status["cleanupMode"]=="maximize" and status["target"] is None and status["missing"] is None
assert status["remaining"] is None and status["recovery"]["folders"] == status["suggestedPrivateBytes"]
for quick in [cli("cleanup"), a.tool("cleanup"), b.tool("cleanup")]:
    assert quick["cleanupMode"]=="maximize" and quick["targetGB"] is None and quick["missingGB"] is None
    assert quick["remainingAfterCleanupGB"] is None and quick["remainingAfterAllGB"] is None
    assert quick["approvalRequired"] and quick["next"]!="target_reached"
    assert quick["estimatedRecoverableGB"]>0 and quick["estimatedTotalGB"]>=quick["estimatedRecoverableGB"], quick
assert status["snapshot"] == a.tool("status")["snapshot"] == b.tool("status")["snapshot"], status
assert status["cursor"]
assert a.tool("changes", {"since": status["cursor"]})["total"] == 0
items = cli("candidates")
assert items == a.tool("candidates") == b.tool("candidates")
assert items["total"] == 1, items
candidate = items["items"][0]
for invalid in [{}, {"gainGB":0},{"gainGB":True},{"targetGB":2,"gainGB":3},
                {"gainGB":1,"excludeKinds":["a","a"]},{"gainGB":1,"focus":"blocked"}]:
    assert a.tool("resolve",dict(invalid,requestID="bad"),True)["code"]=="invalid_arguments"
assert a.tool("resolve",{"gainGB":1,"requestID":"bad","excludeProjects":["unknown"]},True)["code"]=="unknown_exclusion"
goal=a.tool("resolve",{"requestID":"ztest","gainGB":30})
assert cli("resolve","--gain-gb","30","--request-id","ztest")==goal
assert goal["targetFreeBytes"]==goal["baselineFreeBytes"]+30_000_000_000
assert b.tool("resolve",{"requestID":"ztest","gainGB":31},True)["code"]=="request_conflict"
query={"id":goal["resolutionID"],"revision":goal["revision"],"requestID":"zstep"}
advanced=b.tool("continue",query)
assert advanced==a.tool("continue",query)
assert a.tool("continue",dict(query,requestID="stale"),True)["code"]=="revision_conflict"
ready=a.tool("resolution",{"id":query["id"],"focus":"ready"})
assert [i["candidateId"] for i in ready["items"]]==[candidate["candidateId"]],(candidate,ready,a.tool("resolution",{"id":query["id"],"focus":"checked"}))
assert query["id"] in [item["resolutionID"] for item in a.tool("resolutions")["items"]]
assert b.tool("areas",{"focus":"unseen"})["total"]==0
for data in [cli("areas"),cli("reviews"),cli("resolution","--id",query["id"],"--focus","blocked")]:
    assert str(root) not in json.dumps(data) and "Messages" not in json.dumps(data)
# Ten different clients all try to advance the same revision. Only one may commit.
def race(i):
    proc=subprocess.run([binary,"agent","continue","--id",query["id"],"--revision",str(advanced["revision"]),
                         "--request-id","race-"+str(i),"--json"],capture_output=True,timeout=40)
    reply=json.loads(proc.stdout)
    if proc.returncode:
        assert proc.returncode==4 and reply["error"]["code"] in ("not_before","revision_conflict"),reply
        if reply["error"]["code"]=="not_before":
            assert reply["error"]["nextCheckAt"] >= reply["at"]
        return None
    return reply["data"]
with ThreadPoolExecutor(max_workers=10) as pool:
    commits=[v for v in pool.map(race,range(10)) if v]
assert len(commits)==1 and commits[0]["revision"]==advanced["revision"]+1,commits
advanced=commits[0]
assert a.tool("continue",query)["revision"]==query["revision"]+1
assert b.tool("resolution",{"id":query["id"]})["revision"]==advanced["revision"]
for invalid in [0,-5,1000001,True,"200",1.3]:
    assert a.tool("cleanup",{"targetGB":invalid},True)["code"] == "invalid_arguments"
for args in (["--target-gb","0"],["--limit","11"],["--target-gb","200","--target-gb","100"],["--yes"]):
    cli("cleanup",*args,code=2)
for client in [a,b]:
    quick=client.tool("cleanup",{"targetGB":200})
    assert quick["approvalRequired"] and quick["targetGB"]==200 and "items" not in quick
    assert len(json.dumps(quick))<2048 and "path" not in quick
    assert quick["snapshot"]==items["snapshot"]
    assert client.tool("quality",{"fresh":True})["passed"]==1
    assert client.tool("learning")==cli("learning")
    assert client.tool("quality",{"limit":11},True)["code"]=="invalid_arguments"
quick=cli("cleanup","--target-gb","1000000","--fresh","--limit","1")
assert quick["approvalRequired"] and quick["basis"]=="private_checked_sample"
assert quick["checked"]==quick["passed"]==len(quick["items"])
assert all(x["path"]==path for x in quick["items"])
assert cli("status")["target"]==status["target"]
assert candidate["path"] == path and a.tool("explain", {"path": path})["candidateId"] == candidate["candidateId"]
assert b.tool("explain", {"path": path + "/node_modules"})["candidateId"] is None
check = b.tool("check", {"paths": [path, path + "/node_modules"]})
assert [x["eligibleForDialog"] for x in check["items"]] == [True, False]
assert cli("check", "--path", path)["items"][0]["eligibleForDialog"]
assert a.tool("policy") == cli("policy")
private_path = "/Users/demo/Library/Messages/fixture"
hidden = b.tool("check", {"paths":[private_path]})["items"][0]
assert hidden["path"] is None and not hidden["eligibleForDialog"] and private_path not in str(hidden)
args = {"snapshot": items["snapshot"], "requestID": "rp1", "candidates": [candidate["candidateId"]]}
plan = a.tool("prepare", args)
bound=dict(args,resolution=query["id"],revision=advanced["revision"],requestID="rp2")
assert b.tool("prepare",bound,True)["code"]=="candidate_reserved"
pid = plan["planID"]
assert cli("prepare", "--snapshot", args["snapshot"], "--request-id", "rp1",
           "--candidate", candidate["candidateId"])["planID"] == pid
assert b.tool("plan", {"id": pid})["items"] == plan["items"]
assert b.tool("dialog", {"id": pid}, True)["code"] == "app_unavailable"
assert cli("result", "--id", pid)["state"] == "prepared"
assert b.tool("explain", {"path": str(root / "film.mov")})["source"] == "redacted"
assert cli("prepare", "--snapshot", "s", "--candidate", "k", "--request-id", "rp1", code=4)["code"] == "request_conflict"
a.send({"id": 5, "method": "tools/call", "params": {"name": "storage_check", "arguments": {"paths": [path]}}})
a.send({"method": "notifications/cancelled", "params": {"requestId": 5}})
a.close()
b.close()
assert pathlib.Path(path).exists()
print("CLI, zwei MCP-Clients, Eingabegrenzen, Abbruch, EOF und identische Pläne geprüft.")

db = folder / "agent/state.sqlite"
assert db.stat().st_mode & 0o777 == 0o600
assert db.parent.stat().st_mode & 0o777 == 0o700
db.parent.chmod(0o500)
try:
    cli("dialog", "--id", pid, code=5)
    assert pathlib.Path(path).exists()
finally:
    db.parent.chmod(0o700)
assert cli("result", "--id", pid)["state"] == "prepared"
with sqlite3.connect(db) as connection:
    connection.execute("PRAGMA user_version=99")
assert "policy_unreadable" in json.loads(subprocess.check_output([binary, "agent", "status", "--json"]))["warnings"]
cli("prepare", "--snapshot", "s", "--candidate", "k", "--request-id", "other", code=5)
db.rename(db.with_suffix(".missing"))
assert cli("policy", code=5)["code"] == "store_unavailable"
assert not db.exists()
db.symlink_to(db.with_suffix(".missing"))
assert cli("check", "--path", path)["items"][0]["eligibleForDialog"] is False
assert pathlib.Path(path).exists()
print("Fehlender, verlinkter und zu neuer Auftragsspeicher sperren die Löschprüfung.")
