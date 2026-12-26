"""Goal, end of a task and merging speak about the same bytes only once.

One project with older builds that also hold one equal file each. A stack may delete the builds,
merging may share the file. The goal has to count every block for one of them only.
"""
import json
import os
from pathlib import Path
import random
import sqlite3
import subprocess
import sys
import tempfile
import time
sys.path.insert(0,str(Path(__file__).parent))
import stapelwelt
from stapelfund import lzfse

MIB = stapelwelt.MIB
binary = sys.argv[1]
os.umask(0o077)

with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-stapelziel.") as tmp:
    tmp = Path(tmp).resolve(); root = tmp/"root"; home = tmp/"history"; now = time.time()
    env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_TAGE="6",GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
    repo = root/"Documents/Code-Projekte/kiosk"; repo.mkdir(parents=True)
    git = lambda *a: subprocess.run(["/usr/bin/git","-C",repo,"-c","user.email=test@example.invalid","-c","user.name=Test",*a],check=True,capture_output=True,env=env)
    (repo/".gitignore").write_text("review/\n"); git("init","-q"); git("add","."); git("commit","-qm","stand")
    code = stapelwelt.program(tmp)
    shared = random.Random(9).randbytes(40*MIB)
    apps = []
    for i,word in enumerate(stapelwelt.WORDS[:8]):
        a = stapelwelt.app(repo/"review"/word/"Kiosk.app",code,"test.beispiel.kiosk",i,mib=20,shared=shared)
        (repo/"review"/word/"ergebnis.txt").write_text(f"Lauf {i}\n")
        stapelwelt.arrive(repo/"review"/word,int(now-(20-2*i)*stapelwelt.DAY)); apps.append(a)

    def run(*args,data=None):
        p = subprocess.run([binary,*args],env=env,input=data,capture_output=True)
        assert p.stdout, (args,p.stderr.decode()[-800:])
        return json.loads(p.stdout)
    subprocess.run([binary,"erfassen"],env=env,check=True,capture_output=True)
    index, checks = lzfse(home/"stapel.lzfse"), lzfse(home/"stapelpruefung.lzfse")
    stack = next(s for s in index["stacks"] if s["place"] == str(repo/"review"))
    check = next(c for c in checks["items"] if c["stackID"] == stack["id"] and c["keep"] == 3)
    assert {u["path"] for u in check["units"]} == {str(a) for a in apps[:5]}, check
    assert 5*59*MIB < check["gain"] < 5*62*MIB, check["gain"]

    # The goal names both ways. Files in builds that may go are not offered for merging as well.
    goal = run("agent","resolve","--gain-gb","1","--request-id","ziel","--json")["data"]["decision"]
    assert goal["stackEstimateBytes"] == check["gain"], goal
    merge = goal["mergeEstimateBytes"]
    # Three builds stay. One of their equal files may keep its blocks, two can share them.
    assert merge <= 2*41*MIB, (merge/MIB,goal)
    available = run("agent","status","--json")["data"]["recovery"]
    assert available["stacks"] == check["gain"], available
    assert available.get("merge",0) <= 2*41*MIB, available
    assert available["total"] == sum(available.get(part,0) for part in ("stacks","folders","merge")), available
    summary = run("assistent","--json")
    assert summary["recovery"] == available and summary["cleanupMode"]=="maximize", summary["recovery"]
    cleanup = run("agent","cleanup","--json")["data"]
    assert cleanup["stackGB"] == check["gain"]/1e9 and cleanup["targetGB"] is None, cleanup
    assert cleanup["estimatedTotalGB"] == available["total"]/1e9, cleanup
    print(f"ok   Ziel: {goal['stackEstimateBytes']/1e6:.0f} MB aus Stapeln und {merge/1e6:.0f} MB durch Zusammenlegen, ohne Überschneidung")
    left = run("agent","resolve","--gain-gb","2","--exclude-project","kiosk","--request-id","ohne","--json")["data"]["decision"]
    assert left["stackEstimateBytes"] == 0, left
    print("ok   Ausgeschlossenes Projekt zählt nicht")

    # A task starts here. Nothing may be offered, and the goal says what it waits for.
    start = subprocess.run(["/bin/bash","-c",'exec "$@" 3>&1 1>&2',"x",binary,"agent","session","start","--root",repo,"--task","export",
                            "--client","codex","--request-id","aufgabe","--json"],env=env,capture_output=True,check=True)
    session, proof = json.loads(start.stderr)["data"]["sessionID"], start.stdout
    held = run("agent","resolve","--gain-gb","3","--request-id","belegt","--json")["data"]["decision"]
    assert held["stackEstimateBytes"] == 0, held
    print("ok   Während der Aufgabe bietet das Ziel nichts aus dem Stapel an")

    # The end of the task names what stays behind, without a new measurement.
    end = run("agent","session","finish","--id",session,"--outcome","succeeded","--json",data=proof)["data"]
    assert end["stacks"]["bytes"] == check["gain"]+check["laterGain"] and end["stacks"]["confirm"] == "app", end.get("stacks")
    assert end["stacks"]["items"][0]["packageID"] == check["packageID"]
    size = len(json.dumps(end["stacks"]))
    assert size < 900, size
    print(f"ok   Aufgabenende nennt {end['stacks']['bytes']/1e6:.0f} MB, {size} Byte Antwort")
    with sqlite3.connect(next(home.rglob("state.sqlite"))) as db:
        assert db.execute("SELECT count(*) FROM clone_plans").fetchone()[0] == 0
    for a in apps: assert a.exists()
    print("ok   Nichts wurde gelöscht oder vorgemerkt")
