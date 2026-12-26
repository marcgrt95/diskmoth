"""3.3 and 4.0 share schema 6. Either version opens the store of the other, artificial data only.

A stack run that 4.0 had to interrupt stays untouched while 3.3 works, and 4.0 finishes it later.
"""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
sys.path.insert(0,str(Path(__file__).parent))
import stapelwelt

os.umask(0o077)
old, new = map(lambda value: Path(value).resolve(), sys.argv[1:3])
assert all(".build" in app.parts and app.name=="DiskMoth" for app in (old,new))
with tempfile.TemporaryDirectory(prefix="diskmoth-upgrade.",dir="/private/tmp") as tmp:
    base = Path(tmp)
    root, home, now = base/"root", base/"history", time.time()
    env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
    # Only the new version knows the clock of the test. The old one ignores it.
    env["DISKMOTH_TAGE"] = "6"
    place = root/"Werkstatt/ablage"; code = stapelwelt.program(base); place.mkdir(parents=True)
    for i,word in enumerate(stapelwelt.WORDS[:8]):
        stapelwelt.app(place/word/"Kompass.app",code,"test.beispiel.kompass",i,mib=40)
        stapelwelt.arrive(place/word,int(now-(20-2*i)*stapelwelt.DAY))
    inside = sorted(str(p) for p in place.rglob("*"))
    def call(app,*args,codes=(0,3,4,5)):
        p = subprocess.run([app,"agent",*args,"--json"],env=env,capture_output=True,timeout=60)
        assert p.returncode in codes,(args,p.stdout[:300],p.stderr[:300])
        return json.loads(p.stdout)
    def scan(app): subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
    file = home/"agent/state.sqlite"
    scan(old)
    goal = call(old,"resolve","--gain-gb","5","--request-id","before")["data"]["resolutionID"]
    with sqlite3.connect(file) as db:
        assert db.execute("PRAGMA user_version").fetchone()==(6,)
        # An interrupted stack run. 3.3 must neither adopt nor delete it.
        db.execute("INSERT INTO clone_plans VALUES('stack_x','m',3,0,'act','1','needs_recovery',1,1,NULL,1,1)")
        db.execute("""INSERT INTO clone_items(planID,seq,sourceKey,targetKey,contentDigest,temporaryName,state)
                      VALUES('stack_x',1,'/old/a','/old/b','d','stack_x-1','swap_intent')""")
    def pending():
        with sqlite3.connect(file) as db:
            assert db.execute("PRAGMA user_version").fetchone()==(6,)
            assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
            return db.execute("SELECT ruleVersion,state FROM clone_plans WHERE id='stack_x'").fetchall()+db.execute("SELECT state FROM clone_items WHERE planID='stack_x'").fetchall()
    before = pending()
    # The first answer after the update names what is missing instead of an empty list.
    first = call(new,"stacks")["data"]["decision"]
    assert first["state"]=="index_missing" and first["trigger"]=="next_scan",first
    assert call(new,"resolution","--id",goal)["data"]["decision"]["stackEstimateBytes"]==0
    time.sleep(1)
    scan(new)
    ready = call(new,"stacks")["data"]["decision"]
    assert ready["state"]=="ready" and ready["stackCount"]==ready["readyCount"]==1 and ready["gainBytes"]>0,ready
    assert pending()==before
    # Going back: the files of 4.0 lie beside the history and disturb nothing.
    for op in ("status","resolutions","reviews","clones"): assert call(old,op)["ok"],op
    time.sleep(1)
    scan(old)
    assert call(old,"resolution","--id",goal)["ok"]
    assert pending()==before
    again = call(new,"stacks")["data"]["decision"]
    assert again["stackCount"]==1,again
    time.sleep(1)
    scan(new)
    assert call(new,"stacks")["data"]["decision"]["gainBytes"]==ready["gainBytes"]
    assert sorted(str(p) for p in place.rglob("*"))==inside and pending()==before
    print("3.3 → 4.0 → 3.3 → 4.0 OK")
