"""Runs every scenario in its own process and folder. Nothing outside the fixture is touched."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())
stages = ("intent","swap_intent","before_move","moved","swapped","verified","retire_intent","at_remove","leaving","removing","removed")
jobs = [(j,) for j in ("seal","success","approval","race","open","links","stage","original","removal","journal","cancel","places","watch","kept","git","history","swap","deadline",
                       "gain","foreign","full")]+[("lostcrash",m) for m in ("retire_intent:witness","removing:witness","removing:other")]+[("gitlostcrash","removing"),]+[("access",r) for r in ("read","write")]+[("crash",s) for s in stages]+\
    [("gitcrash",s) for s in ("swap_intent","locked","unnamed","moved","verified","retire_intent","leaving","removing")]+\
    [("historycrash",s) for s in ("swap_intent","locked","unnamed","moved","verified","retire_intent","leaving","removing")]
if len(sys.argv)>3 and sys.argv[2]=="gitcost": jobs=[("gitcost",sys.argv[3])]
elif len(sys.argv)>2: jobs=[j for j in jobs if j[0] in sys.argv[2:]]

@contextmanager
def volume(folder,size):
    """An own small APFS container. Other work on this Mac cannot shift its free space."""
    disk, mount = Path(folder)/"disk", Path(folder)/"volume"
    subprocess.run(["/usr/bin/hdiutil","create","-quiet","-type","SPARSE","-fs","APFS","-size",size,"-volname","Stapel",disk],check=True)
    subprocess.run(["/usr/bin/hdiutil","attach","-quiet","-nobrowse","-owners","on","-mountpoint",mount,str(disk)+".sparseimage"],check=True)
    try: yield mount
    finally:
        for _ in range(20):
            if subprocess.run(["/usr/bin/hdiutil","detach","-quiet",mount]).returncode==0: break
            time.sleep(1)

def run(job):
    with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-stapel.") as folder:
        if job[0] not in ("gain","foreign","full"): return scenario(job,folder,Path(folder)/"tree",Path(folder)/"history")
        with volume(folder,"200m" if job[0]=="full" else "1g") as disk:
            home = Path(folder)/"history" if job[0]=="foreign" else disk/"history"
            return scenario(job+((str(disk/"fuellung"),) if job[0]=="full" else ()),folder,disk/"tree",home)

def scenario(job,folder,root,home):
        began = time.monotonic()
        root.mkdir()
        env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),
                   DISKMOTH_RUHE="0",GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
        command = [binary,*job]
        if job[0]=="access":
            # The data of another app, without going near a real one: this process alone may not enter the own folder.
            place = root/"Library/Containers/com.example.editor/Data/tmp/export-1"
            place.mkdir(parents=True)
            (place/"rest.bin").write_bytes(b"x"*4096)
            rule = "file-write*" if job[1]=="write" else "file-read-data"
            command = ["/usr/bin/sandbox-exec","-p",f'(version 1)(allow default)(deny {rule} (subpath "{place.parent.resolve()}"))',*command]
        p = subprocess.run(command,env=env,capture_output=True,text=True,timeout=300)
        if job[0].endswith("crash"):
            if p.returncode!=-signal.SIGKILL: return job,p.stderr or "kein Abbruch",0,""
            p = subprocess.run([binary,job[0].replace("crash","")+"recover",job[1]],env=env,capture_output=True,text=True,timeout=300)
        # Locked files and access rules are part of a scenario and block the cleanup.
        for args in (["/usr/bin/chflags","-R","nouchg",folder],["/bin/chmod","-RN",folder],["/bin/chmod","-R","u+rwx",folder]):
            subprocess.run(args,check=False,stderr=subprocess.DEVNULL)
        error = "" if p.returncode==0 and p.stdout.strip().endswith("OK") else f"{p.returncode} {p.stderr.strip()[-600:]}"
        notes = "" if error or job[0] not in ("gain","full","gitcost") else "\n"+"\n".join("  "+l for l in p.stdout.splitlines()[:-1])
        return job,error,time.monotonic()-began,notes

failed = 0
with ThreadPoolExecutor(3) as pool:
    for job,error,seconds,notes in pool.map(run,jobs):
        print(" ".join(job),"FEHLER "+error if error else f"OK · {seconds:.1f} s"+notes,flush=True)
        failed += bool(error)
print(f"{len(jobs)-failed} von {len(jobs)} Szenarien bestanden.")
sys.exit(failed>0)
