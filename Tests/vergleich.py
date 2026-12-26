"""Same invented disk, two versions, one question: where do 2 GB more come from?

An agent follows only what the answers offer. Counted are its calls, the size of the answers
and the time to the first step a person could confirm. Afterwards the real window confirms
every offer, and a new measurement shows the gap that is left.
"""
from contextlib import closing, contextmanager
import json
import os
from pathlib import Path
import random
import sqlite3
import subprocess
import sys
import tempfile
import time

os.umask(0o077)
MIB = 1024*1024
GB = 1000**3

def blob(seed,mib): return random.Random(seed).randbytes(mib*MIB)

def world(root,env):
    """Scaled practice cases. Returns every path that no offer may touch."""
    def git(*args): subprocess.run(["/usr/bin/git",*map(str,args)],check=True,env=env,capture_output=True)
    code = root/"Documents/Code-Projekte"
    def repo(name):
        r = code/name
        r.mkdir(parents=True)
        (r/".gitignore").write_text("review/\nbuilds/\nbuild/\n.godot/\n")
        (r/"build.sh").write_text("#!/bin/sh\n")
        git("init","-q",r); git("-C",r,"add",".")
        git("-C",r,"-c","user.email=test@example.invalid","-c","user.name=Test","commit","-qm","base")
        git("-C",r,"update-ref","refs/remotes/origin/main","HEAD")
        return r
    def put(path,data):
        path.parent.mkdir(parents=True,exist_ok=True)
        path.write_bytes(data)
        return path
    guarded = {}
    # Check runs with the same export, and originals beside them.
    orbit = repo("orbit")
    export = blob(1,160)
    for i in range(1,8): put(orbit/f"review/lauf-{i}/export.pck",export); put(orbit/f"review/lauf-{i}/bericht.txt",b"bericht %d"%i)
    guarded["Original"] = put(orbit/"assets/original.wav",blob(2,24))
    git("-C",orbit,"add","assets"); git("-C",orbit,"-c","user.email=test@example.invalid","-c","user.name=Test","commit","-qm","original")
    guarded["Einzelstück"] = put(orbit/"review/lauf-1/aufnahme.mov",blob(3,40))
    guarded["Datenbank"] = put(orbit/"build/state.sqlite",blob(4,32)); put(orbit/"review/lauf-2/state.sqlite",blob(4,32))
    # Unpacked apps that exist several times.
    atlas = repo("atlas")
    pack = blob(5,140)
    for i in range(1,6):
        app = atlas/f"review/app-{i}/Atlas.app/Contents"
        put(app/"Resources/data.pck",pack); put(app/"Info.plist",b"<plist/>")
    # A running export and a task that is still at work.
    nova = repo("nova")
    render = blob(6,96)
    for i in range(1,4): put(nova/f"build/teil-{i}.bin",render)
    guarded["Offener Export"] = nova/"build/teil-2.bin"
    git("-C",nova,"worktree","add","-q","-b","aktiv",root/"Worktrees/nova/aktiv")
    guarded["Aktive Aufgabe"] = put(root/"Worktrees/nova/aktiv/build/teil.bin",render)
    # One import cache that both versions may delete.
    spiel = repo("spiel")
    put(spiel/"game/project.godot",b"[application]\n")
    git("-C",spiel,"add","."); git("-C",spiel,"-c","user.email=test@example.invalid","-c","user.name=Test","commit","-qm","spiel")
    git("-C",spiel,"update-ref","refs/remotes/origin/main","HEAD")
    tree = root/".codex/worktrees/demo/spiel"
    git("-C",spiel,"worktree","add","-q","-b","demo",tree)
    cache = tree/"game/.godot/imported"
    put(cache/"demo.png-0123456789abcdef0123456789abcdef.ctex",blob(8,300))
    put(cache/"demo.png-0123456789abcdef0123456789abcdef.md5",b"")
    # Many ordinary folders without a rule. Clones keep the fixture small on disk.
    base = put(root/"seed.bin",blob(7,20))
    for p in range(12):
        r = repo(f"projekt-{p:02d}")
        for k in range(6):
            t = r/f"review/stand-{k}/ausgabe.bin"
            t.parent.mkdir(parents=True)
            subprocess.run(["/bin/cp","-c",base,t],check=True)
    return guarded

@contextmanager
def volume():
    """An own small APFS container. Other work on this Mac cannot shift its free space."""
    with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-vergleich.") as outer:
        disk, mount = Path(outer)/"disk", Path(outer)/"volume"
        subprocess.run(["/usr/bin/hdiutil","create","-quiet","-type","SPARSE","-fs","APFS","-size","12g","-volname","Vergleich",disk],check=True)
        subprocess.run(["/usr/bin/hdiutil","attach","-quiet","-nobrowse","-owners","on","-mountpoint",mount,str(disk)+".sparseimage"],check=True)
        try: yield mount
        finally:
            for _ in range(20):
                if subprocess.run(["/usr/bin/hdiutil","detach","-quiet",mount]).returncode==0: break
                time.sleep(1)

def compare(binary,label):
    with volume() as tmp:
        root = tmp/"root"; home = tmp/"history"
        env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_RUHE="0",
                   GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
        guarded = world(root,env)
        prints = {k:(p.stat().st_ino,p.stat().st_mtime_ns) for k,p in guarded.items()}
        subprocess.run([binary,"erfassen"],env=env,check=True,capture_output=True)
        holder = subprocess.Popen(["/usr/bin/python3","-c","import sys,time\nf=open(sys.argv[1],'r+b')\nprint(1,flush=True)\ntime.sleep(300)",
                                   guarded["Offener Export"]],stdout=subprocess.PIPE)
        holder.stdout.readline()
        start = subprocess.run(["/bin/bash","-c",'exec "$@" 3>&1 1>&2',"x",binary,"agent","session","start","--root",root/"Worktrees/nova/aktiv",
            "--task","export","--client","codex","--request-id","aktiv","--json"],env=env,capture_output=True,check=True)
        assert json.loads(start.stderr)["ok"]
        used = dict(calls=0,bytes=0); trail = []
        def call(*args):
            t = time.monotonic()
            p = subprocess.run([binary,"agent",*args,"--json"],env=env,capture_output=True,timeout=60)
            used["calls"] += 1; used["bytes"] += len(p.stdout); trail.append(args[0])
            if os.environ.get("ANTWORTEN"): print(args[0],len(p.stdout),"B",f"{time.monotonic()-t:.2f} s",p.stdout.decode()[:4000] if os.environ["ANTWORTEN"]=="2" else "",file=sys.stderr)
            return json.loads(p.stdout)
        try:
            began = time.monotonic(); first = None; offered = 0
            data = call("resolve","--gain-gb","2","--request-id","ziel")["data"]
            goal = data["resolutionID"]
            for turn in range(60):
                d = data["decision"]
                offered = d.get("checkedEstimateBytes") or 0; merge = d.get("mergeEstimateBytes") or 0
                if first is None and offered+merge: first = (time.monotonic()-began,dict(used))
                if d["state"] not in ("examining","paused"): break
                # Every round answers with the full state. A second look is only needed after a refusal.
                r = call("continue","--id",goal,"--revision",str(d["revision"]),"--request-id",f"runde-{turn}")
                if r["ok"]: data = r["data"]
                else:
                    time.sleep(max(0.2,min(5,(r["error"].get("nextCheckAt") or 0)-time.time())))
                    data = call("resolution","--id",goal)["data"]
            total = time.monotonic()-began
            next_step = d.get("bestNext")
            if d.get("next") and d["next"]["operation"] in ("clones","resolution"):
                n = d["next"]; extra = [x for k,v in n["args"].items() for x in ("--"+k,str(v))]
                call(n["operation"],*extra)
            work = dict(used)
            # A person confirms everything that the window offers.
            steps = [{"wait":4},{"js":"document.querySelector('[data-page=measures]').click()"},{"wait":2},
                     {"js":"document.querySelector('[data-action=cleanup-select]')?.click();document.querySelector('[data-action=cleanup-confirm]')?.click()"},{"wait":6},
                     {"js":"""window.t=setInterval(()=>{const b=document.querySelector('[data-action=mergeTwins]');if(b&&!b.disabled&&!board.advising)b.click();},200)"""},
                     {"wait":140},{"quit":True}]
            (tmp/"steps.json").write_text(json.dumps(steps))
            app = subprocess.Popen([binary,"--skript",tmp/"steps.json"],env=dict(env,DISKMOTH_TEST_BESTAETIGEN="1"),
                                   stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            # The window measures for 25 seconds after a deletion. Wait for its results, not for a time.
            opened = time.monotonic(); journal = []
            while app.poll() is None and time.monotonic()-opened < 130:
                time.sleep(1)
                with closing(sqlite3.connect(f"file:{home}/agent/state.sqlite?mode=ro",uri=True,timeout=5)) as db:
                    plans = [r[0] for r in db.execute("SELECT state FROM plans")]
                    merges = [r[0] for r in db.execute("SELECT state FROM clone_plans")]
                    journal = db.execute("SELECT state,count(*) FROM clone_items GROUP BY state").fetchall()
                settled = plans and not {"prepared","queued","checking","awaitingConfirmation","executing","settling"} & set(plans)
                if settled and (not merge or merges and not "active" in merges): break
            acted = time.monotonic()-opened
            time.sleep(2); app.terminate(); app.wait(timeout=20)
            if os.environ.get("ANTWORTEN"): print(plans,merges,journal,round(acted),file=sys.stderr)
            for k,p in guarded.items():
                assert (p.stat().st_ino,p.stat().st_mtime_ns)==prints[k],("berührt",k)
            for i in range(1,8): assert (root/f"Documents/Code-Projekte/orbit/review/lauf-{i}/export.pck").read_bytes()==blob(1,160)
            after = call("resolution","--id",goal)["data"]["decision"]
            start_free, now_free = after["baselineFreeBytes"], after["freeBytes"]
        finally:
            holder.kill()
        return dict(version=label,offeredGB=round((offered+merge)/GB,2),firstStepSeconds=first and round(first[0],2),
                    firstStepCalls=first and first[1]["calls"],calls=work["calls"],answerBytes=work["bytes"],seconds=round(total,2),
                    state=d["state"],bestNext=next_step and next_step["summary"],
                    measuredGainGB=round((now_free-start_free)/GB,2),missingAfterGB=round((after["missingNowBytes"] or 0)/GB,2),
                    trail=" ".join(trail[:12])+(" …" if len(trail)>12 else ""),guarded=len(guarded))

if __name__=="__main__":
    for label,binary in zip(("3.2","3.3"),sys.argv[1:3]):
        print(json.dumps(compare(str(Path(binary).resolve()),label),ensure_ascii=False,indent=1),flush=True)
