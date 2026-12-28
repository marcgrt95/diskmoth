"""One goal, two clients. Merging counts before deletions, and every refusal names what helps next.
Also tells apart why hook steps are missing. Artificial data in an own APFS volume only."""
import json
import os
from pathlib import Path
import select
import sqlite3
import subprocess
import sys
import time
from vergleich import GB, MIB, blob, volume

binary = str(Path(sys.argv[1]).resolve())

class Mcp:
    """The other client: its own process over the protocol, nothing shared but the archive."""
    def __init__(self,env):
        self.p = subprocess.Popen([binary,"mcp"],env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE)
        self.send("initialize",{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"second","version":"1"}})
        self.p.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n'); self.p.stdin.flush()
    def send(self,method,params):
        self.p.stdin.write(json.dumps(dict(jsonrpc="2.0",id="r",method=method,params=params)).encode()+b"\n"); self.p.stdin.flush()
        assert select.select([self.p.stdout],[],[],40)[0]
        return json.loads(self.p.stdout.readline())["result"]
    def tool(self,name,args):
        reply = self.send("tools/call",{"name":"storage_"+name,"arguments":args})
        assert not reply["isError"],reply
        return reply["structuredContent"]["data"]
    def close(self): self.p.stdin.close(); self.p.wait(timeout=10)

def setup(tmp):
    root, home = tmp/"root", tmp/"history"
    env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_RUHE="0",
               GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
    def call(*args,ok=True):
        p = subprocess.run([binary,"agent",*map(str,args),"--json"],env=env,capture_output=True,timeout=60)
        reply = json.loads(p.stdout)
        assert reply["ok"]==ok,(args,reply)
        return reply["data"] if ok else reply["error"]
    def git(*args): subprocess.run(["/usr/bin/git","-c","user.email=test@example.invalid","-c","user.name=Test",*map(str,args)],check=True,env=env,capture_output=True)
    def repo(name,files=()):
        r = root/"Documents/Code-Projekte"/name
        r.mkdir(parents=True)
        (r/".gitignore").write_text("review/\nbuild/\n.godot/\n")
        for path,data in files: (r/path).parent.mkdir(parents=True,exist_ok=True); (r/path).write_bytes(data)
        git("init","-q",r); git("-C",r,"add","."); git("-C",r,"commit","-qm","base")
        git("-C",r,"update-ref","refs/remotes/origin/main","HEAD")
        return r
    return root,home,env,call,git,repo

def goals():
    with volume() as tmp:
        root,home,env,call,git,repo = setup(tmp)
        data = blob(1,280)
        orbit, nova = repo("orbit"), repo("nova")
        copies = [orbit/f"review/lauf-{i}/export.pck" for i in range(4)]+[nova/f"build/teil-{i}.bin" for i in range(2)]
        for f in copies: f.parent.mkdir(parents=True,exist_ok=True); f.write_bytes(data)
        # A cache that both versions may delete, and one whose blocks belong to another file as well.
        spiel = repo("spiel",[("game/project.godot",b"[application]\n")])
        for name,own in (("frei",True),("geteilt",False)):
            tree = root/".codex/worktrees"/name/"spiel"
            git("-C",spiel,"worktree","add","-q","-b",name,tree)
            cache = tree/"game/.godot/imported"; cache.mkdir(parents=True)
            stem = "demo.png-0123456789abcdef0123456789abcdef"
            (cache/(stem+".md5")).write_bytes(b"")
            (cache/(stem+".ctex")).write_bytes(blob(2 if own else 3,200))
            if not own:
                subprocess.run(["/bin/cp","-c",cache/(stem+".ctex"),root/"andere.bin"],check=True)
                extra = stem.replace("demo","klein")
                (cache/(extra+".md5")).write_bytes(b""); (cache/(extra+".ctex")).write_bytes(blob(4,12))
        # Folders without a rule used to cost one round each.
        for i in range(40): f = orbit/f"review/bericht-{i}/log.txt"; f.parent.mkdir(parents=True); f.write_bytes(blob(100+i,1))
        subprocess.run([binary,"erfassen"],env=env,check=True,capture_output=True)
        merged = 5*280*MIB

        # 1 GB is covered without a single deletion, in the first answer.
        first = call("resolve","--gain-gb",1,"--request-id","klein")
        assert (first["state"],first["reasonCode"])==("ready","merge_ready"),first
        assert first["mergeEstimateBytes"]==merged and first["checkedEstimateBytes"]==0 and first["readyCount"]==0,first
        assert first["bestNext"] is None and first["decision"]["next"]["operation"]=="clones",first["decision"]
        assert first["merge"]["confirm"]=="app" and first["jobID"] is None

        # 2 GB need the cache as well. What is left has a next step with a proven size.
        second = call("resolve","--gain-gb",2,"--request-id","gross")
        assert second["mergeEstimateBytes"]==merged and second["checkedEstimateBytes"]==200*MIB,second
        assert second["jobID"] is None and second["state"]!="examining","areas without a rule need no further round"
        assert second["afterCheckedBytes"]==second["missingNowBytes"]-merged-200*MIB
        # The shared cache is refused with its reason and its real gain, 12 of 212 MiB.
        assert second["manualCount"]==1 and second["manual"][0]["reason"]=="low_return",(second["manual"],call("cleanup"))
        assert second["manual"][0]["privateBytes"]==12*MIB
        assert second["bestNext"]["step"]=="manual" and second["bestNext"]["bytes"]==12*MIB and second["bestNext"]["basis"]=="private_estimate"
        report = json.loads(subprocess.run([binary,"loeschpruefung","--json",root/".codex/worktrees/geteilt/spiel/game/.godot/imported"],env=env,capture_output=True).stdout)
        assert report["eligibleForDialog"] and not second["checkedEstimateBytes"]>200*MIB,report

        # The other client continues the same case by its number and reads the same evaluation.
        other = Mcp(env)
        same = other.tool("resolution",{"id":second["resolutionID"]})
        volatile = {"freeBytes","freeMeasuredAt","missingNowBytes","afterCheckedBytes","netSinceStartBytes","pathAgeSeconds","decision"}
        assert {k:v for k,v in same.items() if k not in volatile}=={k:v for k,v in second.items() if k not in volatile},(same,second)
        package = other.tool("clones",{})["decision"]
        assert package["packageID"]==second["merge"]["packageID"]==call("clones")["decision"]["packageID"]
        # It cannot confirm. There is no such tool, and the package stays as it is.
        tools = {t["name"] for t in other.send("tools/list",{})["tools"]}
        assert not {t for t in tools if "merge" in t or "confirm" in t or "delete" in t},tools

        # An excluded project neither counts nor waits.
        third = call("resolve","--gain-gb",2,"--exclude-project","nova","--request-id","ohne-nova")
        assert third["mergeEstimateBytes"]==3*280*MIB,third["merge"]

        # A refused cache of an excluded kind is no next step either.
        fourth = call("resolve","--gain-gb",2,"--exclude-kind","godot-game/.godot/imported","--request-id","ohne-spiel")
        assert fourth["manualCount"]==0 and fourth["checkedEstimateBytes"]==0 and (fourth["bestNext"] or {}).get("step")!="manual",fourth

        # Between check and dialog: one file is replaced, then a task starts. Only proven bytes stay.
        swap = copies[3]; stat = swap.stat()
        spare = swap.with_name("neu"); spare.write_bytes(data[:-1]+b"x"); os.utime(spare,ns=(stat.st_atime_ns,stat.st_mtime_ns)); os.replace(spare,swap)
        after = other.tool("resolution",{"id":second["resolutionID"]})
        assert after["mergeEstimateBytes"]==merged-280*MIB,after["merge"]
        start = subprocess.run(["/bin/bash","-c",'exec "$@" 3>&1 1>&2',"x",binary,"agent","session","start","--root",orbit,
            "--task","lauf","--client","codex","--request-id","lauf","--json"],env=env,capture_output=True,check=True)
        lease = json.loads(start.stderr)["data"]
        busy = call("resolution","--id",second["resolutionID"])
        assert busy["mergeEstimateBytes"]<=280*MIB and busy["merge"]["waitingProjects"]==["orbit"],busy["merge"]
        assert busy["bestNext"]["step"]=="merge" and busy["bestNext"]["trigger"]=="session_end" and busy["bestNext"]["projects"]==["orbit"],busy["bestNext"]
        assert busy["bestNext"]["bytes"]>=2*280*MIB,busy["bestNext"]
        other.close()
        sizes = [len(json.dumps(x,ensure_ascii=False,separators=(",",":")).encode()) for x in (first,second,busy)]
        assert max(sizes)<4096,sizes
        print("Ziel: Vorrang, Grund, Übergabe, Ausschluss, Dateitausch und Taskstart OK",sizes)

def hooks():
    with volume() as tmp:
        root,home,env,call,git,repo = setup(tmp)
        r = repo("orbit")
        subprocess.run([binary,"erfassen"],env=env,check=True,capture_output=True)
        def clients(): return {c["client"]:c for c in call("health","--days",7)["clients"]}
        start = subprocess.run(["/bin/bash","-c",'exec "$@" 3>&1 1>&2',"x",binary,"agent","session","start","--root",r,
            "--task","alt","--client","codex","--request-id","alt","--json"],env=env,capture_output=True,check=True)
        assert json.loads(start.stderr)["ok"]
        state = clients()
        # Tasks arrive, steps do not: old hooks. The other client simply was not there.
        assert state["codex"]["diagnosis"]=="steps_missing" and state["codex"]["tasks"]==1,state["codex"]
        assert state["claude"]["diagnosis"]=="silent" and state["claude"]["tasks"]==0,state["claude"]
        assert "ihre Schritte nicht" in call("health","--days",7)["decision"]["summary"]
        db = sqlite3.connect(home/"agent/state.sqlite",timeout=10)
        log = home/"hooks-v3"
        log.mkdir(mode=0o700,exist_ok=True)
        (log/"salt").write_text(json.dumps("a"*32))
        (log/"salt").chmod(0o600)
        fields = [c[1] for c in db.execute("PRAGMA table_info(hook_events)")]
        now = int(time.time())
        def event(client,phase,n,state="acknowledged",code=""):
            row = dict(eventID=f"e_{client}_{phase}_{n}",client=client,phase=phase,state=state,code=code,attempts=1,
                       turnKey=f"t_{client}_{n}",rootKey="root",toolKey="tool" if phase.startswith("step") else None,
                       seq=("begin","step_begin","step_end","end").index(phase)+1,
                       occurredAt=now,updatedAt=now,clientVersion="3.0",sessionID=f"s_{client}_{n}",receivedAt=now,revision=1)
            known = {k:v for k,v in row.items() if k in fields}
            need = [c for c in db.execute("PRAGMA table_info(hook_events)") if c[3] and c[4] is None and c[1] not in known]
            for c in need: known[c[1]] = 0 if "INT" in c[2] else f"x{n}{phase}{client}"
            db.execute(f"INSERT INTO hook_events({','.join(known)}) VALUES({','.join('?'*len(known))})",list(known.values())); db.commit()
        # The same open task started before the first step event: it began before the update.
        db.execute("UPDATE sessions SET startedAt=?",[now-600]); db.commit()
        db.execute("INSERT INTO sessions(id,client,state,startedAt,heartbeatAt,endedAt,ownerDigest,revision) VALUES('s_codex_1','codex','succeeded',?,?,?,'test',1)",[now]*3)
        db.execute("INSERT INTO runs(id,sessionID,startedAt,endedAt) VALUES('r','s_codex_1',?,?)",[now]*2)
        db.execute("INSERT INTO run_steps(stepID,runID,toolKey,basis,startedAt,endedAt,coverage) VALUES('pair','r','tool','hook',?,?,'unknown')",[now]*2)
        for phase in ("begin","step_begin","step_end","end"): event("codex",phase,1)
        assert clients()["codex"]["diagnosis"]=="older_tasks" and clients()["codex"]["olderTasks"]==1,clients()["codex"]
        db.execute("UPDATE sessions SET endedAt=?",[now]); db.commit()
        assert clients()["codex"]["diagnosis"]=="ok" and clients()["codex"]["advice"] is None,clients()["codex"]
        event("claude","begin",1)
        assert clients()["claude"]["diagnosis"]=="partial",clients()["claude"]
        event("claude","step_begin",2,"failed","owner_lost")
        assert clients()["claude"]["diagnosis"]=="failing",clients()["claude"]
        db.close()
        print("Hooks: alt, still, laufende Altaufgabe, lückenhaft, Fehler und vollständig OK")

if __name__=="__main__":
    dict(ziel=goals,hooks=hooks)[sys.argv[2]]()
