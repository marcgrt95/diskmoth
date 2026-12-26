"""Runs every scenario in its own process and folder. Nothing outside the fixture is read."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())
stages = ("intent","staged","swap_intent","before_swap","exchanged","swapped","retire_intent","retired")
jobs = [("content",),("approval",),("race",),("writers",),("exclusions",),("stage",),("resume",),("refusals",),
        ("shared",),("bundle",),("rules",),("index",),
        ("replaced",),("restore",),("late",),("amounts",),("journal",),
        ("small",),("chat",),("portions",),("nogit",),("words",),("slim",)]+[(kind,s) for s in stages for kind in ("crash","burst")]
if len(sys.argv)>2: jobs=[j for j in jobs if j[0] in sys.argv[2:]]

def fixture(folder):
    root = Path(folder)/"tree"
    env = dict(os.environ,DISKMOTH_HOME=str(Path(folder)/"history"),DISKMOTH_WURZEL=str(root),
               DISKMOTH_RUHE="0",GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
    for name in ("alpha","beta"):
        repo = root/"Documents/Code-Projekte"/name
        repo.mkdir(parents=True)
        (repo/".gitignore").write_text("build/\nout/\nnode_modules/\n")
        for args in (["init","-q"],["add",".gitignore"],
                     ["-c","user.email=test@example.invalid","-c","user.name=Test","commit","-qm","base"]):
            subprocess.run(["/usr/bin/git","-C",repo,*args],check=True,env=env)
    return env

def run(job):
    began = time.monotonic()
    with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-merge.") as folder:
        env = fixture(folder)
        p = subprocess.run([binary,*job],env=env,capture_output=True,text=True,timeout=120)
        if job[0] in ("crash","burst"):
            if p.returncode!=-signal.SIGKILL: return job,p.stderr or "kein Abbruch",0
            p = subprocess.run([binary,"recover" if job[0]=="crash" else "burstcheck",job[1]],env=env,capture_output=True,text=True,timeout=120)
        # Locked files and access rules are part of a scenario and block the cleanup.
        subprocess.run(["/bin/chmod","-RN",folder],check=False,stderr=subprocess.DEVNULL)
        subprocess.run(["/usr/bin/chflags","-R","nouchg",folder],check=False,stderr=subprocess.DEVNULL)
        error = "" if p.returncode==0 and p.stdout.strip().endswith("OK") else f"{p.returncode} {p.stderr.strip()[-600:]}"
        return job,error,time.monotonic()-began

if "--viele" in sys.argv:
    # 10.000 files in a volume of their own, so nobody else moves its free space.
    outer = Path(tempfile.mkdtemp(dir="/private/tmp",prefix="diskmoth-merge."))
    disk, mount = outer/"disk", outer/"volume"
    subprocess.run(["/usr/bin/hdiutil","create","-quiet","-type","SPARSE","-fs","APFS","-size","6g","-volname","Viele",disk],check=True)
    subprocess.run(["/usr/bin/hdiutil","attach","-quiet","-nobrowse","-owners","on","-mountpoint",mount,str(disk)+".sparseimage"],check=True)
    try: code = subprocess.run([binary,"many"],env=fixture(mount),timeout=900).returncode
    finally:
        for _ in range(20):
            if subprocess.run(["/usr/bin/hdiutil","detach","-quiet",mount]).returncode==0: shutil.rmtree(outer); break
            time.sleep(1)
    sys.exit(code)

failed = 0
with ThreadPoolExecutor(4) as pool:
    for job,error,seconds in pool.map(run,jobs):
        print(" ".join(job),"FEHLER "+error if error else f"OK · {seconds:.1f} s",flush=True)
        failed += bool(error)
print(f"{len(jobs)-failed} von {len(jobs)} Szenarien bestanden.")
sys.exit(failed>0)
