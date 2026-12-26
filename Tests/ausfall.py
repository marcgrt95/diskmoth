"""The real app, crashed and ended for real. A copy with an identity of its own, started like a person starts it.

Nothing is registered: no login item, no launch agent. Afterwards the copy, its reports and its entry in the
list of known apps are gone.
"""
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

os.umask(0o077)
source = Path(sys.argv[1]).resolve().parents[2]
REPORTS = Path.home()/"Library/Logs/DiagnosticReports"
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
identity = f"io.github.marcgrt95.diskmoth.pruefung{os.getpid()}"

def alive(pid):
    p = subprocess.run(["/bin/ps","-o","stat=","-p",str(pid)],capture_output=True,text=True).stdout.strip()
    return bool(p) and not p.startswith("Z")
def until(what,seconds,text):
    end = time.monotonic()+seconds
    while time.monotonic()<end:
        hit = what()
        if hit: return hit
        time.sleep(.25)
    raise AssertionError(text)

base = Path(tempfile.mkdtemp(dir="/private/tmp",prefix="diskmoth-ausfall."))
app, home, root = base/"Probe.app", base/"history", base/"root"
root.mkdir()
def install(version):
    shutil.rmtree(app,ignore_errors=True)
    shutil.copytree(source,app,symlinks=True)
    info = app/"Contents/Info.plist"; data = plistlib.loads(info.read_bytes())
    data.update(CFBundleIdentifier=identity,CFBundleVersion=version); info.write_bytes(plistlib.dumps(data))
    subprocess.run(["/usr/bin/codesign","--force","--timestamp=none","-s","-",app],check=True,capture_output=True)
def running():
    """Processes of the copy: the app and, apart from it, the second process."""
    out = subprocess.run(["/bin/ps","-axo","pid=,command="],capture_output=True,text=True).stdout.splitlines()
    mine = [l.strip().split(None,1) for l in out if str(app)+"/Contents/MacOS/" in l]
    return ([int(p) for p,c in mine if "--waechter" not in c],[int(p) for p,c in mine if "--waechter" in c])
def look(name):
    try: return json.loads((home/name).read_text())
    except (OSError,ValueError): return None
def start(*more):
    """Through the launch service, so the crash hits an app and not a child of this test."""
    before = running()[0]
    subprocess.run(["/usr/bin/open","-g","--env",f"DISKMOTH_HOME={home}","--env",f"DISKMOTH_WURZEL={root}",app,"--args",*(more or ("--background",))],check=True)
    pid = until(lambda:next((p for p in running()[0] if p not in before),None),30,"startet nicht")
    until(lambda:(look("laufzeit.json") or {}).get("pid")==pid and (home/"app.pid").exists(),30,"schreibt keine Marke")
    return pid
def gone(pid): until(lambda:not alive(pid),30,"endet nicht")
def notice(): return (home/"mitteilung.txt").read_text() if (home/"mitteilung.txt").exists() else ""
def fresh(): (home/"mitteilung.txt").unlink(missing_ok=True); (home/"ausfall.json").unlink(missing_ok=True)
def quiet(seconds,text):
    end = time.monotonic()+seconds
    while time.monotonic()<end:
        assert not running()[0],text
        time.sleep(.5)

try:
    install("29")
    # Orderly ends say nothing: the menu, the signal that also comes at the end of a session, an update.
    steps = base/"quit.json"; steps.write_text(json.dumps([{"wait":1},{"quit":True}]))
    pid = start("--skript",str(steps)); gone(pid); assert look("laufzeit.json")["ended"],"Beenden im Menü"
    pid = start(); assert not look("ausfall.json"); os.kill(pid,signal.SIGTERM); gone(pid); assert look("laufzeit.json")["ended"],"SIGTERM"
    install("30")
    pid = start(); time.sleep(2); assert not look("ausfall.json") and not notice(),"Update meldet nichts"
    print("Beenden, SIGTERM und Update ohne Meldung OK",flush=True)

    # Killed: the next start says so, and nobody starts it before.
    (home/"neustart.json").write_text(json.dumps(dict(on=True,starts=[])))
    os.kill(pid,signal.SIGTERM); gone(pid); pid = start()
    assert until(lambda:running()[1],10,"kein Wächter")
    os.kill(pid,signal.SIGKILL); gone(pid)
    quiet(12,"nach SIGKILL neu gestartet")
    guards = running()[1]
    pid = start(); found = look("ausfall.json"); assert found["kind"] in ("open","killed") and found["to"]>=found["from"],found
    # The person was faster. The old second process must not start another one.
    time.sleep(1); assert len(running()[0])==1
    print("SIGKILL gemeldet, kein Neustart OK",flush=True)

    # A second start of the same archive leaves at once.
    second = subprocess.run([app/"Contents/MacOS/DiskMoth","--background"],env=dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root)),timeout=30,capture_output=True)
    assert second.returncode==0 and running()[0]==[pid],running()
    print("Nie zwei Symbole OK",flush=True)

    # Two starts in the same instant: one stays, the other leaves by itself.
    os.kill(pid,signal.SIGTERM); gone(pid); until(lambda:not running()[1],20,"Wächter bleibt")
    both = [subprocess.Popen([app/"Contents/MacOS/DiskMoth","--background"],env=dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root)),stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL) for _ in range(2)]
    until(lambda:sum(p.poll() is None for p in both)==1,30,"zwei Apps zugleich")
    time.sleep(3); assert sum(p.poll() is None for p in both)==1
    for p in both: p.terminate(); p.wait(30)
    pid = start()
    print("Zwei Starts zugleich, eine App OK",flush=True)

    # A crash: macOS writes its report, the second process starts the app again, three times at most.
    for n in range(3):
        fresh(); os.kill(pid,signal.SIGTRAP); gone(pid)
        pid = until(lambda:next(iter(running()[0]),None),150,f"kein Neustart nach Absturz {n+1}")
        until(lambda:(look("laufzeit.json") or {}).get("pid")==pid,30,"Marke nach dem Neustart")
        assert len(running()[0])==1,running()
        until(lambda:"SIGTRAP" in notice(),100,"Ursache fehlt: "+notice())
        assert (look("ausfall.json") or {}).get("signal")=="SIGTRAP" and len(look("neustart.json")["starts"])==n+1,look("neustart.json")
        until(lambda:running()[1],10,"kein neuer Wächter")
        print(f"Absturz {n+1}: Ursache genannt, einmal neu gestartet OK",flush=True)
        if n==1:
            # Two starts are enough to see the way. The third delay is a minute long, so the limit is set directly.
            rule = look("neustart.json"); rule["starts"].append(int(time.time())); (home/"neustart.json").write_text(json.dumps(rule)); break
    fresh(); os.kill(pid,signal.SIGTRAP); gone(pid)
    until(lambda:not running()[1],150,"Wächter endet nicht")
    quiet(5,"vierter Start in einer Stunde")
    pid = start(); assert look("ausfall.json")["stopped"],look("ausfall.json")
    print("Nach drei Neustarts ist Schluss OK",flush=True)
    # Whoever quits does not get it back, and the second process leaves as well.
    (home/"neustart.json").write_text(json.dumps(dict(on=True,starts=[])))
    os.kill(pid,signal.SIGTERM); gone(pid); until(lambda:not running()[1],20,"Wächter bleibt"); quiet(5,"nach dem Beenden zurück")
    print("Selbst beendet bleibt beendet OK",flush=True)
finally:
    for pid in sum(running(),[]):
        try: os.kill(pid,signal.SIGKILL)
        except ProcessLookupError: pass
    subprocess.run([LSREGISTER,"-u",app],capture_output=True)
    time.sleep(1)
    # Only the reports of this copy.
    for report in REPORTS.glob("DiskMoth-*.ips"):
        try: mine = json.loads(report.read_text().split("\n",1)[0]).get("bundleID")==identity
        except (OSError,ValueError): continue
        if mine: report.unlink()
    # What macOS keeps for every app it has ever started.
    subprocess.run(["/usr/bin/defaults","delete",identity],capture_output=True)
    for place in ("Preferences","Caches","WebKit","HTTPStorages","Saved Application State"):
        for item in (Path.home()/"Library"/place).glob(identity+"*"):
            shutil.rmtree(item) if item.is_dir() else item.unlink()
    shutil.rmtree(base,ignore_errors=True)
