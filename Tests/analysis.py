"""Short machine-readable queries, same Swift projection through CLI and MCP."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
from mcp_client import Client

binary = sys.argv[1]
folder = Path(os.environ["DISKMOTH_HOME"])
assert folder.resolve().parent.name.startswith("diskmoth-analysis.")
db = sqlite3.connect("file:" + str(folder/"agent/state.sqlite") + "?mode=ro", uri=True)
before = db.execute("PRAGMA data_version").fetchone()
scans = sorted(int(p.stem) for p in folder.glob("*.scan"))
project = {"project": "demo"}
a, b = Client("2025-11-25"), Client("2025-06-18")
queries = [
    ("preflight", dict(project,task="export", variant="release"), "knownDemand"),
    ("inbox", project, "total"),
    ("mission", project, "total"),
    ("status", {}, "target"),
    ("investigate", {"from": scans[0], "to": scans[-1]}, "unexplained"),
    ("forecast", dict(project,task="export", variant="release"), "peakP90"),
    ("outcomes", {"project":"local","kind":"cache"}, "items"),
    ("duplicates", project, "total"),
    ("prevent", project, "items"),
]
for op, args, field in queries:
    flags = [value for k, v in args.items() for value in ("--"+k, str(v))]
    response = subprocess.check_output([binary,"agent",op,*flags,"--json"])
    data = json.loads(response)["data"]
    assert a.tool(op,args)[field] == data[field] == b.tool(op,args)[field]
    if op == "forecast":
        assert data["n"] == 10 and data[field] == 9_000_000_000
    if op == "investigate":
        assert data["unexplainedScope"] == {"kind":"scan","from":scans[0],"to":scans[-1]}
    print(op, len(response), "Byte", field, data[field] if field != "items" else len(data[field]))
assert "peakP90" in a.tool("forecast", dict(project,task="export",variant="debug"))
assert b.tool("preflight",project,True)["code"] == "invalid_arguments"
assert a.tool("mission",{"from":100,"to":100},True)["code"] == "invalid_arguments"
assert a.tool("preflight",dict(project,task="export",variant="release"))["planned"]["peak"] == 9_000_000_000
for op, args in [("investigate", {"from":True,"to":100}), ("duplicates",dict(project,budgetMiB=1)),
                 ("duplicates",dict(project,refresh=True,budgetMiB=8193)), ("prevent",dict(project,inspectConfig=1))]:
    assert a.tool(op,args,True)["code"] == "invalid_arguments"
assert db.execute("PRAGMA data_version").fetchone() == before
assert b.tool("cancel", {"id":"R1"}, True)["code"] == "not_owner"
assert a.tool("duplicates",dict(project,refresh=True),True)["code"] == "app_unavailable"
a.close()
b.close()
# A synthetic 2.6 archive must keep all previous sessions and receipt IDs.
old = folder.parent / "version2"
old.mkdir(mode=0o700)
(old/"agent").mkdir(mode=0o700)
legacy = old/"agent/state.sqlite"
legacy.touch(mode=0o600)
marker = old/"agent.initialized"
marker.write_text((folder/"agent.initialized").read_text())
marker.chmod(0o600)
with sqlite3.connect(legacy) as prior:
    db.backup(prior)
    for table in ("contact_checks","loss_points","loss_roots","loss_intervals","loss_episodes","run_windows","run_quality","hook_events","output_traces","run_steps","packages","observations","outcomes","file_hashes","duplicate_reports"):
        prior.execute("DROP TABLE " + table)
    prior.execute("ALTER TABLE artifacts DROP COLUMN registeredBytes")
    prior.execute("ALTER TABLE runs DROP COLUMN bootOffset")
    prior.execute("DROP TABLE jobs")
    prior.execute("""CREATE TABLE jobs(id TEXT PRIMARY KEY,type TEXT CHECK(type='refresh'),archiveID TEXT,
        ownerDigest TEXT,payload TEXT,state TEXT,createdAt INTEGER,deadline INTEGER,revision INTEGER,result TEXT)""")
    prior.execute("INSERT INTO jobs SELECT 'j_prev','refresh',archiveID,'digest','33','completed',1,21,2,'10' FROM meta")
    prior.execute("PRAGMA user_version=2")
prior.close()
legacy.chmod(0o600)
env = dict(os.environ,DISKMOTH_HOME=str(old))
repo = Path(os.environ["DISKMOTH_WURZEL"])/"Documents/Code-Projekte/demo"
subprocess.run(["/bin/bash","-c",'exec "$@" 3>&1 1>&2',"test",binary,"agent","session","start",
    "--client","codex","--task","migration","--root",repo,"--request-id","schema3","--json"],
    env=env,capture_output=True,check=True)
with sqlite3.connect(legacy) as upgraded:
    assert upgraded.execute("PRAGMA user_version").fetchone() == (6,)
    assert upgraded.execute("SELECT result FROM jobs WHERE id='j_prev'").fetchone() == ("10",)
    assert upgraded.execute("SELECT count(*) FROM runs WHERE outcome='succeeded'").fetchone() == (12,)
    assert not upgraded.execute("PRAGMA foreign_key_check").fetchall()
upgraded.close()
db.close()
print("Schema 2 mit Läufen und Prüfbeleg auf 6 aktualisiert.")
print("CLI und beide MCP-Versionen, Eingaben und leere Statistik geprüft.")
