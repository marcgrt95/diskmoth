"""Reproducible cost of two confirmed tool events. Use only with local test builds."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import resource
import sqlite3
import statistics
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser()
parser.add_argument("reference", type=Path)
parser.add_argument("candidate", type=Path)
parser.add_argument("--control", action="store_true")
args = parser.parse_args()
os.umask(0o077)
build = Path(".build").resolve(strict=True)
out = build / "review"
out.mkdir(exist_ok=True)
basis = (out / "basis.txt").read_text().strip()
assert len(basis) == 40
bins = [p.resolve(strict=True) for p in (args.reference, args.candidate)]
assert bins[0] != bins[1]
for binary in bins:
    assert build in binary.parents and binary.name == "DiskMoth"
    subprocess.run(["codesign", "--verify", "--strict", binary.parents[2]], check=True)
spec = importlib.util.spec_from_file_location("bridge", Path("Tools/Hooks/bridge.py"))
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)
raw_index, raw_receipt = bridge.index, bridge.receipt
control = out / "hook-control.jsonl"
median = statistics.median

def usage():
    total = 0
    for target in (resource.RUSAGE_SELF, resource.RUSAGE_CHILDREN):
        u = resource.getrusage(target)
        total += u.ru_utime + u.ru_stime
    return total * 1000

def clock():
    return time.monotonic_ns() / 1e6

def load():
    lines = subprocess.check_output(["ps","-A","-o","%cpu=,comm="],text=True).splitlines()
    top = max((float(row.split()[0]),Path(row.split(None,1)[1]).name) for row in lines if len(row.split())>1)
    v = os.statvfs("/private/tmp")
    thermal = subprocess.run(["pmset","-g","therm"],capture_output=True,text=True)
    pressure = subprocess.run(["sysctl","-n","kern.memorystatus_vm_pressure_level"],capture_output=True,text=True)
    return dict(load=os.getloadavg(),free=v.f_bavail*v.f_frsize,peak=top,
                thermal=thermal.stdout.strip(),pressure=pressure.stdout.strip(),
                compiling=any(Path(row.split(None,1)[1]).name in ("swift-frontend","swiftc","clang") for row in lines if len(row.split())>1))

def exercise(path, binary, client, report):
    tree = path/"tree"
    home = path/"history"
    root = tree/"Documents/Code-Projekte/demo"
    root.mkdir(parents=True)
    home.mkdir()
    bridge.HOME, bridge.ARCHIVE, bridge.BASE, bridge.BINARY = tree,home,home/"hooks-v3",binary
    env = bridge.ENV = dict(HOME=str(tree),PATH="/usr/bin:/bin",DISKMOTH_HOME=str(home),
                          DISKMOTH_WURZEL=str(tree),GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
    subprocess.run(["git","init","-q",root],env=env,check=True)
    subprocess.run(["git","-C",root,"-c","user.name=Test","-c","user.email=test@example.invalid",
                    "commit","-qm","fixture","--allow-empty"],env=env,check=True)
    subprocess.run([binary,"erfassen"],env=env,check=True,capture_output=True,timeout=60)
    bridge.BASE.mkdir(mode=0o700,exist_ok=True)
    folder = root/"review/r"
    folder.mkdir(parents=True)
    for n in range(3812):
        (folder/f"probe-{n:04}.txt").touch()
    dbfile = home/"agent/state.sqlite"
    def sizes():
        return [f.stat().st_size if f.exists() else 0 for f in (Path(str(dbfile)+suffix) for suffix in ("","-wal","-shm"))]
    worker = bridge.Worker()
    def submit(name,tool=None):
        data = dict(hook_event_name=name,session_id="demo",turn_id="one",cwd=str(root))
        if tool:
            data.update(tool_use_id=tool,tool_name="Read" if tool=="read" else "Bash",tool_input={"command":"pytest"})
        bridge.receive(client,data)
        worker.drain()
        assert not worker.retry and not list(bridge.BASE.glob("*.json")), "delivery"
    submit("UserPromptSubmit")
    db = sqlite3.connect(dbfile.as_uri()+"?mode=ro",uri=True,isolation_level=None)
    def receipt(event,action,*a,**kw):
        start, cpu = clock(),usage()
        try:
            return raw_receipt(event,action,*a,**kw)
        finally:
            metrics["receipts"] += 1
            metrics[action+"_ms"] += clock()-start
            metrics[action+"_cpu"] += usage()-cpu
    def index(root,declared,deadline,*a,**kw):
        start, cpu = clock(),usage()
        result = raw_index(root,declared,deadline,*a,**kw)
        metrics["scan_ms"] += clock()-start
        metrics["scan_cpu"] += usage()-cpu
        metrics["deadline_left_ms"].append((deadline-time.monotonic())*1000)
        return result
    bridge.receipt,bridge.index = receipt,index
    try:
        for i in range(-1,11):
            tool = "read" if i==-1 else f"pair{i}"
            metrics = {k:0 for k in ("receipts","cpu_ms","wall_ms","scan_ms","scan_cpu",
                        "receive_ms","attach_ms","ack_ms","receive_cpu","attach_cpu","ack_cpu")}
            metrics["deadline_left_ms"] = []
            samples = [sizes()]
            for phase in ("PreToolUse","PostToolUse"):
                t, c = clock(),usage()
                submit(phase,tool)
                metrics["cpu_ms"] += usage()-c
                metrics["wall_ms"] += clock()-t
                samples.append(sizes())
                if phase=="PreToolUse":
                    count, = db.execute("""SELECT count(*) FROM output_traces JOIN run_steps USING(stepID)
                          WHERE endedAt IS NULL AND change='baseline' AND relativePath LIKE 'review/r/%'""").fetchone()
                    if db.execute("SELECT 1 FROM sqlite_master WHERE name='hook_baselines'").fetchone():
                        for body, in db.execute("SELECT packet FROM hook_baselines"):
                            batch = json.loads(body)
                            count += len(batch) if isinstance(batch,list) else batch["count"]
                    metrics["baseline_count"]=count
                    assert count==(0 if i==-1 else 3812), (count,metrics["deadline_left_ms"])
            assert db.execute("SELECT count(*) FROM run_steps WHERE basis='hook' AND endedAt IS NOT NULL").fetchone()[0]==i+2
            assert not db.execute("SELECT 1 FROM output_traces WHERE change='baseline'").fetchone()
            ack, = db.execute("""SELECT count(*) FROM hook_events WHERE phase LIKE 'step_%'
                           AND state='acknowledged' AND code IS NULL""").fetchone()
            assert ack==2*(i+2)
            metrics["ack_count"]=2
            if i==-1:
                assert not metrics["deadline_left_ms"]
            if i>0:
                for key,values in zip(("db_bytes","wal_bytes","shm_bytes"),zip(*samples)):
                    metrics[key]=values
                report["pairs"].append(metrics)
    finally:
        db.close()
        bridge.receipt,bridge.index = raw_receipt,raw_index
    submit("Stop")

mode = "control" if args.control else "candidate"
if not args.control:
    previous = [json.loads(row) for row in control.read_text().splitlines()]
    assert len(previous)==8 and all(row["valid"] and row["basis"]==basis for row in previous)
def ratio(rows,client,key):
    samples = [[p[key] for r in rows if r["client"]==client and r["build"]==b for p in r["pairs"]] for b in (0,1)]
    assert all(len(s)==20 for s in samples)
    return median(samples[1])/median(samples[0])
rows=[]
with (control if args.control else out/"hook-cost.jsonl").open("w") as log:
    for block,b in enumerate((0,1,1,0)):
        for client in bridge.CLIENTS:
            row=dict(mode=mode,build=b,client=client,block=block,basis=basis,pairs=[],before=load(),valid=False,cause="incomplete")
            try:
                with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
                    exercise(Path(tmp),bins[b],client,row)
                row["after"]=load()
                row["valid"]=all(s["pressure"]=="1" and not s["compiling"] for s in (row["before"],row["after"]))
                row["cause"]=None if row["valid"] else "load"
            except Exception as error:
                row["cause"]=type(error).__name__
                raise
            finally:
                print(json.dumps(row),file=log,flush=True)
                rows.append(row)
ok=all(r["valid"] for r in rows)
for client in bridge.CLIENTS:
    for b in (0,1):
        pairs=[p for r in rows if r["client"]==client and r["build"]==b for p in r["pairs"]]
        receipts=sum(p["receipts"] for p in pairs)
        print(client,b,receipts,"cpu",median(p["cpu_ms"] for p in pairs),"wall",median(p["wall_ms"] for p in pairs),
              "p95",sorted(p["wall_ms"] for p in pairs)[18])
        ok &= receipts==(120 if args.control or not b else 80)
    for key in ("cpu_ms","wall_ms"):
        noise=abs(ratio(rows if args.control else previous,client,key)-1)
        change=ratio(rows,client,key)-1
        limit=max(.05,noise*2)
        print(client,key,"noise",noise,"change",change)
        ok &= noise<=.05 and (args.control or change<=(-limit if key=="cpu_ms" else limit))
raise SystemExit(0 if ok else 1)
