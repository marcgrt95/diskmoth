"""4.0 and 4.1 share schema 6. Either version opens the store of the other, artificial data only.

4.1 answers from the findings of 4.0 at once, measures after its first scan, merges small files, and 4.0 still
works with everything that is left behind.
"""
import hashlib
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
    base = Path(tmp); root, home, now = base/"root", base/"history", time.time()
    env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_RUHE="0",DISKMOTH_TAGE="6",
               GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
    place = root/"Werkstatt/ablage"; code = stapelwelt.program(base); place.mkdir(parents=True)
    for i,word in enumerate(stapelwelt.WORDS[:8]):
        stapelwelt.app(place/word/"Kompass.app",code,"test.beispiel.kompass",i,mib=40)
        stapelwelt.arrive(place/word,int(now-(20-2*i)*stapelwelt.DAY))
    # What 4.0 took for a stack: the parts of a device backup.
    backup = root/"Library/Application Support/MobileSync/Backup/00008110-000A1B2C"
    for i in range(24):
        part = backup/f"{i*10+3:02x}"; part.mkdir(parents=True); (part/f"{i:040x}").write_bytes(os.urandom(12<<20)); stapelwelt.arrive(part,int(now-(30-i)*stapelwelt.DAY))
    # The same small files in two projects.
    small = {}
    for name in ("alpha","beta"):
        repo = root/"Documents/Code-Projekte"/name; (repo/"build").mkdir(parents=True); (repo/".gitignore").write_text("build/\n")
        subprocess.run(["/usr/bin/git","init","-q",repo],check=True,env=env)
        for i in range(40):
            data = hashlib.sha256(b"%d"%i).digest()*4096; (repo/f"build/{i}.bin").write_bytes(data); small[repo/f"build/{i}.bin"] = data
    def call(app,*args,codes=(0,3,4,5)):
        p = subprocess.run([app,"agent",*args,"--json"],env=env,capture_output=True,timeout=90)
        assert p.returncode in codes,(args,p.stdout[:300],p.stderr[:300])
        return json.loads(p.stdout)
    def scan(app): subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True); time.sleep(1)
    def titles(answer): return [i["title"] for i in answer["data"]["items"]]
    file = home/"agent/state.sqlite"
    def sound():
        with sqlite3.connect(file) as db:
            assert db.execute("PRAGMA user_version").fetchone()==(6,) and db.execute("PRAGMA integrity_check").fetchone()==("ok",)
    scan(old); sound()
    first = call(old,"stacks"); assert first["data"]["total"]==2,titles(first)
    goal = call(old,"resolve","--gain-gb","5","--request-id","before")["data"]["resolutionID"]
    assert call(old,"clones")["data"]["decision"]["state"]=="empty"
    # No scan yet: the packages are there, the size is openly missing.
    early = call(new,"stacks"); assert early["data"]["decision"]["state"]=="ready" and all(i["ownBytes"] is None for i in early["data"]["items"]),early
    assert call(new,"resolution","--id",goal)["ok"] and call(new,"simulators")["data"]["decision"]["state"]=="index_missing"
    scan(new); sound()
    ready = call(new,"stacks")["data"]
    assert ready["total"]==1 and ready["decision"]["gainBytes"]==first["data"]["decision"]["gainBytes"],ready
    row = ready["items"][0]
    assert 0<row["ownBytes"]<=row["occupiedBytes"]*1.01 and {"occupiedBytes","growth7dBytes","gainBytes"}<=set(row),row
    clones = call(new,"clones")["data"]["decision"]; assert clones["state"]=="ready" and clones["count"]==40,clones
    # The real window merges, afterwards the older version reads the same store.
    steps = [{"wait":3},{"js":"document.querySelector('[data-page=measures]').click()"},{"js":"""window.t=setInterval(()=>{const b=document.querySelector('[data-action=mergeTwins]');
      if(document.querySelector('.merge-bar')){clearInterval(window.t);return;}if(!b||Date.now()-(window.l||0)<3000)return;window.l=Date.now();b.click();},150)"""}]+[{"wait":2}]*60
    (base/"steps.json").write_text(json.dumps(steps+[{"quit":True}]))
    app = subprocess.Popen([new,"--skript",base/"steps.json"],env=dict(env,DISKMOTH_TEST_ZUSAMMENLEGEN="confirm"),stdout=subprocess.DEVNULL)
    end = time.monotonic()+110
    while time.monotonic()<end and (call(new,"clones")["data"].get("lastResult") or {}).get("count")!=40: time.sleep(2)
    app.terminate(); app.wait(30)
    words = (home/"dialog-confirm.txt").read_text(); assert "40 gleiche Dateien zusammenlegen?" in words and words.count("/build/")==40 and "/build · 40 Dateien" in words,words[:400]
    done = call(new,"clones")["data"]["lastResult"]; assert done["count"]==40 and done["skipped"]==[],done
    assert all(p.read_bytes()==data for p,data in small.items()); sound()
    for op in ("status","resolutions","reviews","clones","stacks"): assert call(old,op)["ok"],op
    assert call(old,"clones")["data"]["lastResult"]["count"]==40
    scan(old); sound()
    assert call(old,"stacks")["data"]["total"]==2 and call(old,"resolution","--id",goal)["ok"]
    scan(new); sound()
    again = call(new,"stacks")["data"]; assert again["total"]==1 and again["decision"]["gainBytes"]==ready["decision"]["gainBytes"],again
    print("4.0 → 4.1 → 4.0 → 4.1 OK")
