"""Same invented disk, 3.3 and 4.0, one question: what has piled up unnoticed, and how much of it can go?

The world of stapelwelt.py lies in an APFS volume of its own, so other work on this Mac cannot shift the
free space. An agent follows only what the answers offer. Then the real window confirms every package,
one dialog per stack, and the volume itself says how much became free.
"""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import time
sys.path.insert(0,str(Path(__file__).parent))
import stapelwelt
from vergleich import GB, volume

PRESS = """window.t=setInterval(()=>{
  if(document.querySelector('.piles [role=progressbar]')||Date.now()-(window.last||0)<900)return;
  const b=document.querySelector('[data-action=stackRun]');
  window.last=Date.now();
  if(b&&!b.disabled){b.click();return;}
  const heads=[...document.querySelectorAll('.pile:not(.open) .pile-head')];
  if(heads.length)heads[(window.n=(window.n||0)+1)%heads.length].click();
},200)"""

def free(path):
    s = os.statvfs(path)
    return s.f_bavail*s.f_frsize

def look(path):
    st = path.lstat()
    return st.st_ino, st.st_mtime_ns, sum(1 for _ in path.rglob("*")) if path.is_dir() else st.st_size

def compare(binary,label):
    with volume() as disk:
        root, home = disk/"root", disk/"history"; root.mkdir()
        env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_TAGE="6",
                   DISKMOTH_RUHE="0" if label == "3.3" else "900",GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
        cases = stapelwelt.build(root,disk,time.time())
        stay = {p:look(p) for c in cases.values() for p in map(Path,c["stay"])}
        go = [Path(p) for c in cases.values() for p in c["go"]]
        used = dict(calls=0,bytes=0)
        def call(*args):
            p = subprocess.run([binary,"agent",*args,"--json"],env=env,capture_output=True,timeout=60)
            used["calls"] += 1; used["bytes"] += len(p.stdout)
            return json.loads(p.stdout)
        began = time.monotonic()
        subprocess.run([binary,"erfassen"],env=env,check=True,capture_output=True)
        scan = time.monotonic()-began
        # 3.3 knows no stacks. Its best answer is the goal, followed as long as it goes on by itself.
        goal = call("resolve","--gain-gb","2","--request-id","ziel")["data"]; d = goal["decision"]
        for turn in range(40):
            if label != "3.3" or d["state"] not in ("examining","paused"): break
            r = call("continue","--id",goal["resolutionID"],"--revision",str(d["revision"]),"--request-id",f"runde-{turn}")
            if r["ok"]: d = r["data"]["decision"]
            else:
                time.sleep(1); d = call("resolution","--id",goal["resolutionID"])["data"]["decision"]
        found = ready = 0; stacked = d.get("stackEstimateBytes") or 0
        if label != "3.3":
            answer = call("stacks")["data"]
            found, ready = answer["decision"]["stackCount"], answer["decision"]["readyCount"]
        offered = (d.get("checkedEstimateBytes") or 0)+(d.get("mergeEstimateBytes") or 0)+stacked
        work = dict(used)
        os.sync(); before = free(disk); confirmed = 0
        if ready:
            (disk/"steps.json").write_text(json.dumps([{"wait":3},{"js":"(document.querySelector('[data-page=stacks]')||document.querySelector('[data-page=measures]')).click()"},{"wait":1},{"js":PRESS},{"wait":420},{"quit":True}]))
            app = subprocess.Popen([binary,"--skript",disk/"steps.json"],env=dict(env,DISKMOTH_TEST_STAPEL="confirm"),stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            opened = time.monotonic()
            while app.poll() is None and time.monotonic()-opened < 400:
                time.sleep(1)
                with closing(sqlite3.connect(f"file:{home}/agent/state.sqlite?mode=ro",uri=True,timeout=5)) as db:
                    plans = [r[0] for r in db.execute("SELECT state FROM clone_plans WHERE ruleVersion=3")]
                if plans.count("completed") >= ready: break
            time.sleep(3); app.terminate(); app.wait(timeout=30)
            confirmed = len(plans)
        os.sync(); time.sleep(3); after = free(disk)
        gone = sum(not p.exists() for p in go)
        touched = [str(p)[len(str(root)):] for p,old in stay.items() if not p.exists() or look(p) != old]
        # Items inside a package that stays may be listed as going. Their folder changes its count, nothing else.
        touched = [p for p in touched if not any(str(g).startswith(str(root)+p+"/") for g in go) or not (root/p[1:]).exists()]
        assert not touched, touched
        return dict(version=label,stacks=sum(1 for c in cases.values() if c["place"]),found=found,ready=ready,offeredGB=round(offered/GB,2),
                    calls=work["calls"],answerBytes=work["bytes"],confirmations=confirmed,removed=gone,removable=len(go),
                    measuredGB=round((after-before)/GB,2),scanSeconds=round(scan,1),guarded=len(stay),touched=0)

if __name__ == "__main__":
    for label,binary in zip(("3.3","4.0"),sys.argv[1:3]):
        print(json.dumps(compare(str(Path(binary).resolve()),label),ensure_ascii=False),flush=True)
