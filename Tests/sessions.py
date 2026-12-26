"""Two real MCP connections, CLI proof pipe and child exit handling."""
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import time

binary = sys.argv[1]
folder = Path(os.environ["DISKMOTH_HOME"])
root = Path(os.environ["DISKMOTH_WURZEL"])
assert folder.parent == root.parent and str(root.resolve()).startswith("/private/tmp/diskmoth-sessions.")
tree = root / "Worktrees/demo/tree9"
db = sqlite3.connect(folder / "agent/state.sqlite")


def call(*args, proof="", code=0):
    proc = subprocess.run([binary, "agent", *args, "--json"], input=proof, text=True, capture_output=True, timeout=45)
    assert proc.returncode == code, (args, proc.stdout[:300], proc.stderr[:300])
    value = json.loads(proc.stdout)
    return value["error" if code else "data"]


def start(request):
    # fd 3 is a pipe to the parent, never a command-line or log field.
    script = 'exec "$@" 3>&1 1>&2'
    response = subprocess.run(["/bin/bash", "-c", script, "diskmoth", binary, "agent", "session", "start",
        "--client", "codex", "--task", "test", "--request-id", request, "--root", str(tree), "--json"],
        capture_output=True, timeout=40, check=True)
    secret = response.stdout.decode()
    assert len(secret) == 65 and secret.strip() not in response.stderr.decode()
    return json.loads(response.stderr)["data"]["sessionID"], secret


from mcp_client import Client

# Reuse the committed synthetic change from SessionTests. A local merge hint
# must be identical via both clients, without releasing the registered proof.
hint_id = db.execute("""SELECT x.sessionID FROM artifact_sources x JOIN artifacts a ON a.id=x.artifactID
                        WHERE a.canonicalPath=?""",(str(tree/"review/check"),)).fetchone()[0]
ref = "refs/remotes/origin/main"
def fixture_git(*args):
    return subprocess.check_output(["git","-c","core.hooksPath=/dev/null","-C",tree,*args],text=True).strip()
prior_main = fixture_git("rev-parse",ref)
with db:
    db.execute("UPDATE sessions SET recheckAt=NULL WHERE endedAt IS NOT NULL")
fixture_git("update-ref",ref,"HEAD")
client = Client("2025-11-25")
try:
    cli = call("inbox","--session",hint_id)["items"][0]
    mcp = client.tool("inbox",{"session":hint_id})["items"][0]
    assert cli == mcp and cli["suggestedReviews"] == 1 and cli["eligible"] == 0
    assert cli["outputs"][0]["mergeReview"]["basis"] == "ancestor"
    assert cli["outputs"][0]["state"] == "review"
    # Old schema-3 tasks had no finish snapshot. Use the real per-worktree
    # reflog and the commit time range in this artificial archive.
    committed = int(fixture_git("log","-1","--format=%ct"))
    with db:
        db.execute("DELETE FROM session_identity WHERE sessionID=?", (hint_id,))
        db.execute("UPDATE sessions SET startedAt=?,endedAt=? WHERE id=?", (committed-1,committed+1,hint_id))
    old_hint = call("inbox","--session",hint_id)["items"][0]
    assert old_hint["eligible"] == 0
    assert old_hint["outputs"][0]["mergeReview"]["basis"] == "reflog-ancestor", old_hint
finally:
    client.close()
    fixture_git("update-ref",ref,prior_main)
assert "suggestedReviews" not in call("inbox","--session",hint_id)["items"][0]
print("CLI und MCP zeigen denselben Merge-Hinweis ohne Löschfreigabe.")

a, b = Client("2025-11-25"), Client("2025-06-18")
try:
    args = {"root":str(tree),"client":"claude","task":"test","requestID":"mcp-1"}
    first = a.tool("session_start",args)
    assert first["preflight"]["unknown"] >= 1
    assert a.tool("session_start",args)["sessionID"] == first["sessionID"]
    other = b.tool("session_start",dict(args,requestID="mcp-2",client="codex"))
    s = first["sessionID"]
    assert a.tool("session_heartbeat",{"id":s})["state"] == "active"
    assert b.tool("session_heartbeat",{"id":s},True)["code"] == "not_owner"
    assert b.tool("session_finish",{"id":s,"outcome":"failed"},True)["code"] == "not_owner"
    assert a.tool("sessions",{"project":"demo"})["total"] == 2
    own = a.tool("preflight",{"session":s})
    assert len(own["parallel"]) == 1 and own["planned"]["task"] == "test"
    assert a.tool("preflight",{"session":s,"task":"test"},True)["code"] == "invalid_arguments"
    path = tree / "out" / "test.log"
    path.parent.mkdir(exist_ok=True)
    path.write_text("test")
    output = {"path":str(path),"kind":"test-log","purpose":"unit","retain":"until-review"}
    assert b.tool("register",dict(output,session=s),True)["code"] == "not_owner"
    a.tool("register",dict(output,session=s))
    b.tool("register",dict(output,session=other["sessionID"],retain="temporary"))
    info = call("explain","--path",str(path))
    assert info["origin"]["shared"] and info["origin"]["conflict"] and info["origin"]["reviewState"] == "pending"
    result = a.tool("session_finish",{"id":s,"outcome":"succeeded"})
    assert a.tool("session_start",args,True)["code"] == "session_ended"
    assert result["pendingReview"] == 1 and "other_session" in result["blockers"]
    assert b.tool("summary",{"session":s})["runID"] == first["runID"]
    assert b.tool("run",{"id":first["runID"]})["overlap"]
    b.tool("session_finish",{"id":other["sessionID"],"outcome":"succeeded"})
    assert b.tool("mission",{"id":first["runID"]})["total"] == 1
    package = a.tool("inbox",{"session":s})["items"][0]
    assert package["eligible"] == 0 and package["states"]["review"] == 1
    assert b.tool("runs",{"project":"demo","since":"24h","limit":1})["nextPage"]
finally:
    a.close()
    b.close()

s, secret = start("private-cli")
assert call("session","heartbeat","--id",s,proof="a"*64+"\n",code=4)["code"] == "not_owner"
assert call("session","heartbeat","--id",s,proof=secret)["state"] == "active"
path.unlink()
path.write_text("new")
assert not call("explain","--path",str(path))["origin"]["current"]
batch = []
for name, kind in [("test.wav","test-audio"),("fertig.wav","final-asset"),("film.mov","test-export")]:
    p = tree / "out" / name
    p.write_text("fixture")
    batch.append(dict(output,path=str(p),kind=kind,retain="temporary"))
before = db.execute("SELECT COUNT(*) FROM artifacts").fetchone()
for invalid in [batch * 34, batch + [dict(output,path=str(tree.parent/"tree1"/"builds"))]]:
    call("register","--session",s,"--batch",proof=secret+json.dumps(invalid),code=2)
    assert db.execute("SELECT COUNT(*) FROM artifacts").fetchone() == before
ids = call("register","--session",s,"--batch",proof=secret+json.dumps(batch+[output]))["artifactIDs"]
assert all(db.execute("SELECT retain FROM artifacts WHERE id=?",(i,)).fetchone()[0]=="keep" for i in ids[:3])
assert call("explain","--path",str(path))["origin"]["artifactID"] == ids[-1]
assert call("explain","--path",batch[-1]["path"])["source"] == "redacted"
call("session","finish","--id",s,"--outcome","succeeded",proof=secret)
inbox = call("inbox","--session",s)["items"][0]
assert inbox["eligible"] == 0 and "film.mov" not in str(inbox)
assert sum(x.get("source")=="redacted" for x in inbox["outputs"]) == 3
assert not any(secret.strip() in str(row) for row in db.iterdump())
print("CLI-Besitznachweis, Stapel, zwei MCP-Verbindungen, Widersprüche, neue Generation und Medienschutz geprüft.")

def wrapper(action, stop=False):
    command = [binary,"messen","--client","codex","--task","smoke","--variant","debug",
               "--pfad",str(tree/"out"),"--json","--","/bin/sh","-c",action]
    child = subprocess.Popen(command,stdout=subprocess.PIPE,stderr=subprocess.PIPE,cwd=tree)
    if stop:
        deadline = time.monotonic() + 15
        while not (tree/"out"/"ready").exists() and time.monotonic() < deadline:
            time.sleep(.05)
        child.send_signal(signal.SIGTERM)
    stdout, stderr = child.communicate(timeout=45)
    assert stdout, (child.returncode, stderr[:300])
    return child.returncode, json.loads(stdout)["data"]

code, report = wrapper("echo fixture > out/kurz.log; rm out/kurz.log; exit 7")
assert code == 7 and report["outcome"] == "failed"
code, report = wrapper("touch out/ready; exec sleep 15",True)
assert code == 143 and report["outcome"] == "cancelled", (code,report)
code, report = wrapper("sleep 6")
assert code == 0 and report["sampleCount"] >= 3
print("Kurzlebige Datei, Kindfehler, SIGTERM, reguläres Ende und Zwischenmessung geprüft.")

# A new, explicitly measured review folder needs a manual review. A pre-existing
# one must never be adopted on the next run.
fixture = tree/"review"/"auto"
cmd = [binary,"messen","--client","claude","--task","visual","--variant","smoke",
       "--pfad",str(fixture),"--json","--",sys.executable,"-c",
       "import pathlib,sys; p=pathlib.Path(sys.argv[1]); p.mkdir(parents=True,exist_ok=True); (p/'test.log').write_text('TAP version 13\\n')",str(fixture)]
for expected in [1,0]:
    # Cross the first heartbeat. The stored revision changes before registration.
    invocation = cmd.copy()
    if expected:
        invocation[-2] = "import time; time.sleep(61); " + invocation[-2]
    result = subprocess.run(invocation,cwd=tree,check=True,capture_output=True,timeout=100)
    record = json.loads(result.stdout)["data"]
    assert b"DiskMoth" in result.stderr
    packet = call("inbox","--session",record["sessionID"])["items"][0]
    assert packet["count"] == expected and packet["eligible"] == 0, packet
    if expected:
        assert packet["states"] == {"review":1}
        assert record["sampleCount"] >= 3 and "registration_incomplete" not in json.loads(result.stdout)["warnings"]
        print("Prüfausgabe nach 61 Sekunden und erneuertem Kontakt erfasst.",flush=True)
export = tree/"out"/"Deliverable.app"
command = [binary,"messen","--client","codex","--task","release","--pfad",str(export),"--json","--","/bin/mkdir",str(export)]
result = subprocess.run(command,cwd=tree,check=True,capture_output=True,timeout=45)
observed = call("inbox","--session",json.loads(result.stdout)["data"]["sessionID"])["items"][0]
assert observed["eligible"] == 0 and observed["states"] == {"release_build":1}, observed
assert db.execute("SELECT retain FROM artifacts WHERE canonicalPath=?", (str(export),)).fetchone() == ("keep",)

# The wrapper detects new app outputs without treating a failed export as a success.
for status in (0, 7):
    path = tree/"review"/("app-" + str(status))
    creator = """import pathlib,sys
app = pathlib.Path(sys.argv[1])/"Demo.app/Contents"
exe = app/"MacOS/Demo"
exe.parent.mkdir(parents=True)
exe.write_bytes(b"fixture")
exe.chmod(0o755)
(app/"Resources").mkdir()
(app/"Resources/Demo.pck").write_bytes(b"GDPCsynthetic")
(app/"Info.plist").write_text('<plist version="1.0"><dict><key>CFBundleExecutable</key><string>Demo</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>')
sys.exit(int(sys.argv[2]))"""
    command = [binary,"messen","--client","codex","--task","export","--variant","debug","--pfad",str(path),
               "--json","--",sys.executable,"-c",creator,str(path),str(status)]
    result = subprocess.run(command,cwd=tree,capture_output=True,timeout=45)
    assert result.returncode == status
    end = json.loads(result.stdout)["data"]
    packet = call("inbox","--session",end["sessionID"])["items"][0]
    assert packet["eligible"] == 0 and packet["states"] == {"review":1},packet
    assert packet["outputs"][0]["kind"] == "test-export"
    assert end["outputCheck"]["reported"] == 1 and end["pendingReview"] == 1

# Recreate the 2.5 layout in a separate synthetic archive. Preserve an existing rule.
old = root.parent / "old"
(old/"agent").mkdir(parents=True,mode=0o700)
old.chmod(0o700)
oldFile = old/"agent"/"state.sqlite"
marker = old/"agent.initialized"
marker.write_text(db.execute("SELECT archiveID FROM meta").fetchone()[0])
marker.chmod(0o600)
oldFile.touch(mode=0o600)
with sqlite3.connect(oldFile) as target:
    db.backup(target)
    for table in ["contact_checks","loss_points","loss_roots","loss_intervals","loss_episodes","run_windows","run_quality","hook_events","output_traces","run_steps","session_identity","run_budgets","packages","observations","outcomes","file_hashes","duplicate_reports","artifact_sources","artifacts","run_roots","runs","session_roots","sessions"]:
        target.execute("DROP TABLE " + table)
    target.execute("ALTER TABLE plans DROP COLUMN blocked")
    target.execute("INSERT INTO preferences VALUES('before','category','cache','keep',NULL,1)")
    target.execute("PRAGMA user_version=1")
target.close()
oldFile.chmod(0o600)
legacy = dict(os.environ,DISKMOTH_HOME=str(old))
def oldCall(*args):
    return json.loads(subprocess.check_output([binary,"agent",*args,"--json"],env=legacy))["data"]
assert oldCall("status")["agentStore"] == "unavailable"
with sqlite3.connect(oldFile) as before:
    assert before.execute("PRAGMA user_version").fetchone()[0] == 1
request = subprocess.run(["/bin/bash","-c",'exec "$@" 3>&1 1>&2',"test",binary,"agent","session","start",
    "--client","codex","--task","migration","--root",tree,"--request-id","upgrade","--json"],
    env=legacy,capture_output=True)
assert request.returncode == 0, request.stderr[:300]
assert oldCall("policy")["items"][0]["id"] == "before"
with sqlite3.connect(oldFile) as after:
    assert after.execute("PRAGMA user_version").fetchone()[0] == 6
    assert not after.execute("PRAGMA foreign_key_check").fetchall()
print("Additives Upgrade von Schema 1 mit vorhandener Schutzregel geprüft.")

# Independent tasks write to disjoint roots. Simultaneous APFS use must still be flagged.
def parallel(n):
    directory = tree/"out"/str(n)
    directory.mkdir()
    return subprocess.Popen([binary,"messen","--client","codex","--task","parallel","--pfad",directory,
                             "--json","--","/bin/sh","-c","echo test > result.log; sleep 2"],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,cwd=directory)

left,right = parallel(1),parallel(2)
for proc in (left,right):
    out, err = proc.communicate(timeout=45)
    assert proc.returncode == 0, err
    result = json.loads(out)["data"]
    assert result["overlap"] and result["sharedBytes"] is None and result["comparableGrowth"] is not None

examples = Path(__file__).resolve().parents[1]/"Docs"
for command in [[examples/"codex-build.sh","test","debug","/usr/bin/true"], [examples/"claude-session.py","test","debug"]]:
    completed = subprocess.run(command, env=dict(os.environ, DISKMOTH_BIN=binary), input=b"",
                               cwd=tree, capture_output=True, timeout=60,check=True)
    record = json.loads(completed.stdout)
    summary = record.get("data",record)
    assert summary["outcome"] == "succeeded"
    assert "budget" in summary and not summary["outputCheck"]["grantsDeletion"]
print("Zwei parallele Prozesse mit getrennten Wurzeln und beide Beispiele geprüft.")
