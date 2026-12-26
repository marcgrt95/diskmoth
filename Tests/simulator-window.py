"""Real window, real dialog, one device in a set of its own. Escape leaves it, the button resets exactly this one."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time
import uuid

os.umask(0o077)
app = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-simulator-window.") as tmp:
    base = Path(tmp); root, home = base/"root", base/"history"
    devices = root/"Library/Developer/CoreSimulator/Devices"; devices.mkdir(parents=True)
    env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_RUHE="0")
    def simctl(*args): return subprocess.run(["/usr/bin/xcrun","simctl","--set",devices,*args],check=True,capture_output=True,text=True,timeout=120).stdout.strip()
    runtime = next(r for r in json.loads(simctl("list","runtimes","-j"))["runtimes"] if r["isAvailable"] and "iOS" in r["identifier"])
    kind = runtime["supportedDeviceTypes"][0]["identifier"]
    ids = [simctl("create",name,kind,runtime["identifier"]) for name in ("Probe Links","Probe Rechts")]
    try:
        boxes = []
        for n,device in enumerate(ids):
            box = devices/device/"data/Containers/Bundle/Application"/str(uuid.uuid4()).upper()/f"Pendel{n}.app"; box.mkdir(parents=True)
            (box/"Info.plist").write_bytes(plistlib.dumps(dict(CFBundleIdentifier=f"invalid.pendel{n}",CFBundleName=f"Pendel{n}",CFBundleExecutable="x")))
            (box/"karte.bin").write_bytes(os.urandom((60-20*n)<<20)); boxes.append(box)
        subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
        answer = json.loads(subprocess.run([app,"agent","simulators","--json"],env=env,check=True,capture_output=True).stdout)["data"]
        assert answer["total"]==2 and answer["items"][0]["udid"]==ids[0] and answer["items"][0]["ownBytes"]>=60<<20 and answer["items"][0]["appNames"]==["Pendel0"],answer
        for mode in ("escape","confirm"):
            steps = [{"wait":3},{"js":"document.querySelector('[data-page=measures]').click()"},{"js":"""window.pick=setInterval(()=>{
              const b=document.querySelector('[data-action=simReset][data-value="%s"]');if(!b||b.disabled)return;
              if(document.querySelector('.sim-result')){clearInterval(window.pick);return;}
              if(Date.now()-(window.last||0)<4000)return;window.last=Date.now();window.n=(window.n||0)+1;if(window.n>1&&'%s'==='escape'){clearInterval(window.pick);return;}b.click();},100)""" % (ids[0],mode)}]
            steps += [{"wait":1},{"text":str(base/"seen.txt")}]*170
            (base/"steps.json").write_text(json.dumps(steps+[{"quit":True}]))
            p = subprocess.Popen([app,"--skript",base/"steps.json"],env=dict(env,DISKMOTH_TEST_SIMULATOR=mode),stdout=subprocess.DEVNULL)
            dialog, end = home/f"simulatordialog-{mode}.txt", time.monotonic()+180
            seen = lambda:(base/"seen.txt").read_text() if (base/"seen.txt").exists() else ""
            done = (lambda:dialog.exists()) if mode=="escape" else (lambda:"ist zurückgesetzt" in seen())
            while time.monotonic()<end and not done(): time.sleep(.3)
            time.sleep(3); text = seen(); p.terminate(); p.wait(30)
            assert dialog.exists(),text[-2500:]
            words = dialog.read_text()
            assert "„Probe Links“ zurücksetzen?" in words and "Pendel0" in words and "Pendel1" not in words and words.endswith("Abbrechen\n\nDaten löschen und zurücksetzen"),words
            assert boxes[0].exists()==(mode=="escape") and boxes[1].exists(),(mode,text[-2500:])
            if mode=="confirm": assert "ist zurückgesetzt" in text and "gemessen" in text,text[-2500:]
            print(mode,"OK",flush=True)
        log = json.loads((home/"aktionen.json").read_text()) if (home/"aktionen.json").exists() else None
        assert set(json.loads(simctl("list","devices","-j"))["devices"][runtime["identifier"]][n]["udid"] for n in (0,1))==set(ids)
        print("Beide Geräte noch da, Nachbar unberührt OK")
    finally:
        for device in ids: subprocess.run(["/usr/bin/xcrun","simctl","--set",devices,"delete",device],capture_output=True)
