"""3.2 and 3.3 share schema 6. Either version opens the store of the other, artificial data only."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time

os.umask(0o077)
old, new = map(lambda value: Path(value).resolve(), sys.argv[1:3])
assert all(".build" in app.parts and app.name=="DiskMoth" for app in (old,new))
with tempfile.TemporaryDirectory(prefix="diskmoth-upgrade.",dir="/private/tmp") as tmp:
    base = Path(tmp)
    root, home = base/"root", base/"history"
    env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_RUHE="0",
               GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
    data = os.urandom(20*1024*1024)
    files = []
    for name in ("alpha","beta"):
        repo = root/"Documents/Code-Projekte"/name
        (repo/"build").mkdir(parents=True)
        (repo/".gitignore").write_text("build/\n")
        subprocess.run(["/usr/bin/git","init","-q",repo],check=True,env=env)
        files.append(repo/"build/data.bin")
        files[-1].write_bytes(data)
    def call(app,*args):
        p = subprocess.run([app,"agent",*args,"--json"],env=env,capture_output=True,timeout=40)
        assert p.returncode in (0,3,4,5),(args,p.stdout[:300],p.stderr[:300])
        return json.loads(p.stdout)
    def scan(app): subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
    scan(old)
    goal = call(old,"resolve","--gain-gb","5","--request-id","before")["data"]["resolutionID"]
    file = home/"agent/state.sqlite"
    with sqlite3.connect(file) as db:
        assert db.execute("PRAGMA user_version").fetchone()==(6,)
        # A row of the former pair preview. The new version must not adopt, resume or delete it.
        db.execute("""INSERT INTO clone_plans VALUES('legacy','m',1,0,'act','1','needs_recovery',1,1,NULL,1,1)""")
        db.execute("""INSERT INTO clone_items(planID,seq,sourceKey,targetKey,contentDigest,temporaryName,state)
                      VALUES('legacy',1,'/old/a','/old/b','d','.diskmoth-x','swapped')""")
    def legacy():
        with sqlite3.connect(file) as db:
            assert db.execute("PRAGMA user_version").fetchone()==(6,)
            assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
            return db.execute("SELECT state FROM clone_plans WHERE id='legacy'").fetchall()+db.execute("SELECT state FROM clone_items WHERE planID='legacy'").fetchall()
    before = legacy()
    # The first answer after the update is honest about the missing comparison.
    first = call(new,"clones")["data"]["decision"]
    assert first["state"]=="index_missing" and first["trigger"]=="next_scan",first
    assert call(new,"resolution","--id",goal)["data"]["decision"]["mergeEstimateBytes"]==0
    time.sleep(1)
    scan(new)
    ready = call(new,"clones")["data"]["decision"]
    assert ready["state"]=="ready" and ready["count"]==1,ready
    assert legacy()==before
    # Going back leaves an unknown archive file aside.
    for op in ("status","resolutions","reviews"): assert call(old,op)["ok"]
    time.sleep(1)
    scan(old)
    assert call(old,"resolution","--id",goal)["ok"] and call(new,"clones")["data"]["decision"]["coverage"]=="partial"
    assert legacy()==before and all(f.read_bytes()==data for f in files)
    print("3.2 → 3.3 → 3.2 → 3.3 OK")
