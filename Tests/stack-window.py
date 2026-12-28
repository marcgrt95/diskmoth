"""Real window, real dialog, real deletion of artificial builds in a folder of its own.

Escape leaves everything, a stop puts the rest back, the button removes exactly the listed builds.
With --aufgabe a task works beside the builds: the card turns once it ends, and an approval runs by itself
after the second look. That rule is five minutes long and stays so in the test.
"""
from concurrent.futures import ThreadPoolExecutor
import atexit
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import time

import stapelwelt

os.umask(0o077)
app = Path(sys.argv[1]).resolve()
now, day = int(time.time()), 86400

with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-stack-window.") as tmp:
    base = Path(tmp)
    root, home = base/"root", base/"history"
    env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_RUHE="0",
               GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")

    code = stapelwelt.program(base)
    parts = {f"teil-{n}.dat":b"x"*64 for n in range(1500)}
    def build(place,count,extra=None):
        """Signed builds of one app. Only compiled parts differ, so the newest replace the older ones."""
        def one(i):
            folder = place/f"lauf-{i:04d}"
            stapelwelt.app(folder/"Pendel.app",code,"invalid.example.pendel",f"1.{i}",mib=28,extra=extra)
            stapelwelt.arrive(folder,now-(count+1-i)*day)
            return folder
        with ThreadPoolExecutor(4) as pool: return list(pool.map(one,range(count)))

    def cli(*args,code=0):
        p = subprocess.run([app,"agent",*args,"--json"],env=env,capture_output=True,timeout=45)
        assert p.returncode==code,(args,p.returncode,p.stdout[:400],p.stderr[:200])
        assert len(p.stdout)<=4096,(args,len(p.stdout))
        return json.loads(p.stdout)
    def there(folders): return [f.exists() for f in folders]
    def dialog(mode): return home/f"stapeldialog-{mode}.txt"
    def seen(): return (base/"seen.txt").read_text() if (base/"seen.txt").exists() else ""
    def run(test,action):
        """The real app with the page open. It writes down what it shows every two seconds."""
        for mode in ("escape","confirm"): dialog(mode).unlink(missing_ok=True)
        (base/"seen.txt").unlink(missing_ok=True)
        steps = [{"wait":3},{"js":"document.querySelector('[data-page=stacks]').click()"},{"wait":1},{"js":"""window.pick=setInterval(()=>{
          if(!document.querySelector('.pile.open')){document.querySelector('.pile-head')?.click();return;}
          %s
        },60)""" % action}]+[{"wait":2},{"text":str(base/"seen.txt")},{"preview":str(base/"preview.txt")}]*500
        (base/"steps.json").write_text(json.dumps(steps+[{"quit":True}]))
        process = subprocess.Popen([app,"--skript",base/"steps.json"],env=dict(env,DISKMOTH_TEST_STAPEL=test),stdout=subprocess.DEVNULL)
        atexit.register(lambda:process.poll() is None and process.kill())
        return process
    def until(what,seconds,process):
        began = time.monotonic()
        while time.monotonic()-began<seconds and process.poll() is None:
            if what(): return time.monotonic()-began
            time.sleep(.3)
        text = seen()
        process.kill(); process.wait(10)
        raise AssertionError(text[:3000])
    def window(test,action,done,seconds=300):
        """Runs until `done` holds, then five seconds more, and returns the last screen."""
        process = run(test,action)
        try:
            until(done,seconds,process)
            time.sleep(5)
            return seen()
        finally: process.terminate(); process.wait(30)
    # A single click must survive the initial inventory refresh.
    press = "const b=document.querySelector('[data-action=%s]');if(!b||b.disabled)return;clearInterval(window.pick);b.click();"

    def task(tree,name):
        start = subprocess.run(["/bin/bash","-c",'exec "$@" 3>&1 1>&2',"x",app,"agent","session","start","--root",tree,
            "--task",name,"--client","codex","--request-id",name,"--json"],env=env,capture_output=True)
        assert start.returncode==0,start.stderr[:600]
        session = json.loads(start.stderr)["data"]["sessionID"]
        return lambda: subprocess.run([app,"agent","session","finish","--id",session,"--outcome","succeeded","--json"],
                                      env=env,input=start.stdout,capture_output=True,check=True)

    if "--regeln" in sys.argv:
        # The rules file is gone, and a forged note claims an approval. Neither may delete or offer anything.
        apps = [f/"Pendel.app" for f in build(root/"Downloads/pendel",12)]
        subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
        (home/"stapelregeln.vorhanden").touch(); (home/"stapelregeln.json").unlink(missing_ok=True)
        note = home/"stapelvormerkung.json"
        note.write_text(json.dumps([dict(stackID=cli("stacks")["data"]["items"][0]["id"],title="„pendel“ in Downloads",at=now-600,paths=[str(apps[0])],approved=True)]))
        locked = run("confirm","")
        until(lambda:"Regeln zurücksetzen" in seen(),60,locked); time.sleep(4)
        text = seen()
        assert "endete mit dem Neustart" in text and "Das Löschen bleibt gesperrt, bis" in text,text[:2500]
        assert not any(w in text for w in ("löschen …","vormerken …","Größte zuerst","Von Hand auswählen")),text[:2500]
        locked.terminate(); locked.wait(30)
        freed = run("confirm","document.querySelector('[data-action=stackRules]')?.click();const b=document.querySelector('[data-action=stackNoted]');if(b&&!document.querySelector('[data-action=stackRules]')){clearInterval(window.pick);b.click();}")
        until(lambda:"löschen …" in seen() and "Regeln zurücksetzen" not in seen(),120,freed)
        until(lambda:not note.exists(),30,freed)
        freed.terminate(); freed.wait(30)
        assert json.loads((home/"stapelregeln.json").read_text())["silent"]==[] and all(there(apps)) and not dialog("confirm").exists()
        print("Verlorene Regeln sperren, ein Klick beginnt neu; gefälschte Notiz bleibt Text OK",flush=True)
        sys.exit(0)

    if "--schritte" in sys.argv:
        # File states of Codex: a decision of its own, with a dialog that names what exists nowhere else.
        tree = root/"Documents/Code-Projekte/fernglas"; tree.mkdir(parents=True)
        def git(*args,**more): return subprocess.run(["/usr/bin/git","-C",tree,"-c","user.email=test@example.invalid","-c","user.name=Test",*args],
                                                     check=True,env=dict(env,**more),capture_output=True,text=True).stdout.strip()
        git("init","-q")
        (tree/"notiz.txt").write_text("bleibt"); git("add","."); git("commit","-qm","base")
        for n in range(3):
            (tree/"entwurf.bin").write_bytes(os.urandom(120<<20))
            index = dict(GIT_INDEX_FILE=str(base/f"index-{n}"))
            git("add","-A",**index)
            point = git("commit-tree",git("write-tree",**index),"-m","schritt")
            git("update-ref",f"refs/codex/turn-diffs/checkpoints/lauf/{n}",point)
        (tree/"entwurf.bin").unlink()
        def state(): return git("for-each-ref"),git("status","--porcelain"),git("rev-parse","HEAD")
        before = state()
        assert "checkpoints/lauf/2" in before[0]
        time.sleep(2)
        subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
        answer = cli("stacks")["data"]
        item = next(x for x in answer["items"] if x["state"]=="own_decision")
        assert "packageID" not in item and "removableBytes" not in item,item
        # An agent may point at it. The offer opens nothing, a click on it leads straight to the dialog.
        assert cli("stack","dialog","--id",item["id"],code=3)["error"]["code"]=="app_unavailable"
        offered = run("escape","clearInterval(window.pick);")
        until(lambda:"Du entscheidest" in seen(),60,offered)
        assert cli("stack","dialog","--id",item["id"])["data"]["state"]=="offered"
        until(lambda:"schlägt vor, „" in seen(),60,offered); time.sleep(4)
        offered.terminate(); offered.wait(30)
        assert not dialog("escape").exists() and state()==before
        # A double click in the middle of a scan, and one more. It waits, then leads to one dialog and not to a second.
        screen = window("escape","""if(board.scanning||board.advising||!document.querySelector('.pile-approval [data-action=stackSteps]'))return;
          clearInterval(window.pick);
          // Even a small scan may finish between two timer ticks. Click in the busy render.
          const observer=new MutationObserver(()=>{
            if(!board.scanning&&!board.advising)return;
            const b=document.querySelector('.pile-approval [data-action=stackSteps]');
            if(!b||b.disabled)return;
            observer.disconnect();b.click();b.click();
            setTimeout(()=>window.webkit.messageHandlers.storage.postMessage({action:'stackSteps',value:b.dataset.value}),1500);
          });
          observer.observe(document.body,{subtree:true,childList:true,attributes:true});
          document.getElementById('scan').click();""",dialog("escape").exists,120)
        assert "Noch ist nichts gelöscht" not in screen,screen[-1500:]
        assert not (home/"stapelwunsch.json").exists(),"Der Vorschlag ist mit dem Klick erledigt"
        report = cli("stacks")
        assert "checks_outdated" not in report.get("warnings",[]),report
        item = next((x for x in report["data"]["items"] if x["state"]=="own_decision"),None)
        assert item is not None and "packageID" not in item,report
        assert item["onlyThere"]==3 and item["removableBytes"]>300<<20,item
        words = dialog("escape").read_text()
        assert words.startswith("3 Zwischenstände von Codex löschen?") and "entwurf.bin" in words and "3 Dateiversionen" in words and "index.lock" in words and "Ich brauche die früheren Fassungen" in words,words
        assert state()==before,"Abbrechen darf nichts ändern"
        print("Zwischenstände: Dialog nennt Einzelstücke, Abbrechen lässt alles stehen OK",flush=True)
        finish = task(tree,"bauen")
        busy = run("escape","")
        until(lambda:"Erst muss die Aufgabe fertig sein." in seen(),150,busy)
        assert "Löschen der Zwischenstände prüfen …" not in seen(),seen()[:2000]
        busy.terminate(); busy.wait(30); finish()
        print("Zwischenstände: warten, solange eine Aufgabe läuft OK",flush=True)
        screen = window("confirm",press % "stackSteps",lambda:"Zwischenstände von Codex gelöscht" in seen(),200)
        after = state()
        assert "checkpoints" not in after[0] and after[1:]==before[1:],after
        git("fsck","--connectivity-only")
        held = sum(f.stat().st_size for f in (tree/".git/objects").rglob("*") if f.is_file())
        assert held < 1<<20,held
        print("Zwischenstände gelöscht, Commit und Arbeitskopie unberührt OK",flush=True)
        sys.exit(0)

    if "--aufgabe" in sys.argv:
        tree = root/"Documents/Code-Projekte/pendel"; tree.mkdir(parents=True)
        (tree/".gitignore").write_text("ablage/\n")
        for args in (["init","-q"],["add",".gitignore"],["-c","user.email=test@example.invalid","-c","user.name=Test","commit","-qm","base"]):
            subprocess.run(["/usr/bin/git","-C",tree,*args],check=True,env=env)
        apps = [f/"Pendel.app" for f in build(tree/"ablage",12)]
        time.sleep(2)
        finish = task(tree,"bauen")
        subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
        waiting = cli("stacks")["data"]
        assert waiting["decision"]["state"]=="waiting" and waiting["items"][0]["gainAfterTasksBytes"]>200*1024*1024,waiting
        window_ = run("escape","")
        until(lambda:"vormerken …" in seen() and "löschen …" not in seen(),40,window_)
        finish()
        took = until(lambda:"löschen …" in seen() and "vormerken …" not in seen(),120,window_)
        window_.terminate(); window_.wait(30)
        print(f"Aufgabe endet, Karte kippt nach {took:.0f} s ohne Scan OK",flush=True)

        finish = task(tree,"testen")
        subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
        window_ = run("confirm",press % "stackLater")
        until(lambda:dialog("confirm").exists(),60,window_)
        words = dialog("confirm").read_text()
        assert words.startswith("9 ältere Builds löschen, sobald") and "24 Stunden" in words and words.endswith("Löschen vormerken"),words
        until(lambda:"Zum Löschen vorgemerkt · 9 Pakete" in seen(),30,window_)
        # One build changes after the approval. It has to stay.
        (apps[2]/"Contents/notiz.txt").write_text("neu")
        time.sleep(20)
        assert all(there(apps)),"zu früh gelöscht"
        finish()
        waited = until(lambda:not apps[0].exists() and not apps[8].exists(),840,window_)
        until(lambda:"8 Pakete gelöscht" in seen(),30,window_)
        window_.terminate(); window_.wait(30)
        assert there(apps)==[False,False,True]+[False]*6+[True]*3,there(apps)
        assert waited>=290,waited
        print(f"Vorgemerkt, {waited:.0f} s nach der Aufgabe gelöscht, Geändertes blieb OK",flush=True)
        sys.exit(0)

    folders = build(root/"Downloads/pendel",16,parts)
    began = time.monotonic()
    subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
    print(f"Scan und Beweise für 16 Builds mit je 1500 Dateien in {time.monotonic()-began:.0f} s",flush=True)
    apps = [f/"Pendel.app" for f in folders]

    screen = window("escape",press % "stackRun",dialog("escape").exists)
    words = dialog("escape").read_text()
    listed, stays = words.split("Bleibt\n")
    assert words.startswith("13 ältere Builds löschen?") and "lassen sich nicht wiederherstellen" in words,words
    assert all(str(f) in listed for f in apps[:13]) and all(str(f) in stays and str(f) not in listed for f in apps[13:]),words
    assert words.endswith("Abbrechen\n\nEndgültig löschen"),words
    assert all(there(apps)) and "Du hast das Löschen abgebrochen. Nichts gelöscht." in screen and "ältere Builds gelöscht" not in screen and "Pakete gelöscht" not in screen,screen[-1500:]
    print("Abbrechen lässt alles stehen OK",flush=True)

    overview = cli("stacks")["data"]
    assert overview["decision"]["state"]=="ready" and overview["items"][0]["units"]==13,overview
    package = overview["items"][0]["packageID"]
    detail = cli("stacks","--id",package,"--limit","2")["data"]
    assert detail["total"]==13 and len(detail["items"])==2 and detail["nextPage"] and detail["items"][0]["witness"],detail
    assert cli("stack","dialog","--id",package,code=3)["error"]["code"]=="app_unavailable"
    for bad in (("stack","dialog","--id",package,"--confirm","true"),("stack","dialog","--id",package,"--paths","/x")): cli(*bad,code=2)
    os.environ.update(DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_RUHE="0")
    from mcp_client import Client
    client = Client("2025-11-25")
    reply = client.call("tools/call",{"name":"storage_stacks","arguments":{}})
    assert reply["result"]["structuredContent"]["data"]["items"][0]["packageID"] and len(json.dumps(reply["result"]["structuredContent"]).encode())<=4096,reply
    refused = client.call("tools/call",{"name":"storage_stack_dialog","arguments":{"id":"s_"+"0"*64,"confirm":True}})
    assert refused.get("error") or refused["result"]["isError"],refused
    client.close()
    print("Zwei kurze Antworten bis zum Paket OK",flush=True)

    # An agent may offer the package while the app runs. The offer alone opens no dialog.
    running = run("confirm","clearInterval(window.pick);")
    until(lambda:"löschen …" in seen(),40,running)
    package = cli("stacks")["data"]["items"][0]["packageID"]
    assert cli("stack","dialog","--id",package)["data"]["state"]=="offered"
    until(lambda:"schlägt vor, „" in seen(),240,running)
    time.sleep(4)
    running.terminate(); running.wait(30)
    screen = seen()
    assert not dialog("confirm").exists() and all(there(apps)),screen[:1500]
    print("Vorschlag eines Agenten erscheint, öffnet aber nichts OK",flush=True)

    # A package picked by hand says that it has no proof. The newest versions cannot be picked.
    # Before the click the card names what lies nowhere else, and shows it with Quick Look. The dialog closes the view.
    sketch = folders[4]/"skizze.png"
    sketch.write_bytes(__import__("base64").b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="))
    stapelwelt.arrive(folders[4],now-13*day)
    # Refresh the proof after introducing the unique file, before testing manual selection.
    subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
    (base/"preview.txt").unlink(missing_ok=True)
    screen = window("confirm","""const list=document.querySelectorAll('[data-pile-pick]');
      if(!list.length){document.querySelector('[data-action=stackPick]')?.click();return;}
      const free=[...list].filter(x=>!x.disabled);if(list.length-free.length!==3)return;
      const mine=free.find(x=>x.dataset.pilePick.endsWith('lauf-0004'));
      if(!mine.checked){mine.click();return;}
      const look=document.querySelector('.pile-loss [data-path$="lauf-0004/skizze.png"]');
      if(!window.looked){if(look){window.looked=Date.now();look.click();}return;}
      if(Date.now()-window.looked<9000)return;
      %s""" % (press % "stackChosen"),lambda:"1 Paket gelöscht. " in seen())
    words = dialog("confirm").read_text()
    assert words.startswith("1 ausgewähltes Paket löschen?") and "Du hast selbst ausgewählt, was du löschen möchtest. DiskMoth kann nicht bestätigen, dass du es nicht mehr brauchst." in words and str(folders[4]) in words and "Brich im Zweifel ab" in words and "Ich habe nachgesehen" in words,words
    assert there(folders)==[i!=4 for i in range(16)],(there(folders),screen[-1500:])
    print("Auswahl von Hand löscht genau dieses Paket OK",flush=True)
    views = (base/"preview.txt").read_text().splitlines()
    assert any(v.startswith(str(sketch.resolve())+" · ") or v.startswith(str(sketch)+" · ") for v in views) and views[-1]=="",views
    print("Vorschau zeigt die Datei, die verloren geht, und schließt vor dem Dialog OK",flush=True)

    # The person stops while the first builds already disappear. Whatever is left is whole and in its place.
    subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
    screen = window("confirm","""const run=document.querySelector('[data-action=stackRun]');
      if(!window.asked){if(!run||run.disabled||Date.now()-(window.last||0)<900){window.asked=!!document.querySelector('.piles [role=progressbar]');return;}window.last=Date.now();run.click();return;}
      const stop=document.querySelector('[data-action=stackStop]');
      if(stop&&/Löscht [0-9]/.test(document.querySelector('.piles').textContent)){clearInterval(window.pick);stop.click();}""",lambda:"Du hast gestoppt" in seen())
    left = [a for a in apps if a.exists()]
    assert 3<len(left)<15 and "Du hast gestoppt" in screen,(len(left),screen[-1800:])
    assert all(len(list((a/"Contents/Resources").iterdir()))==1500 and (a/"Contents/MacOS/Pendel").exists() for a in left)
    assert not any(p.name.startswith("stack_") for p in (home/"ablage").iterdir()),list((home/"ablage").iterdir())
    print(f"Stopp mittendrin, {len(left)} Builds unversehrt an ihrem Platz OK",flush=True)

    # A fresh pile goes down to the rule in one run.
    shutil.rmtree(root/"Downloads/pendel")
    apps = [f/"Pendel.app" for f in build(root/"Werkstatt/granit",16)]
    subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
    screen = window("confirm",press % "stackRun",lambda:" gelöscht. " in seen())
    assert "gelöscht" in screen and there(apps)==[False]*13+[True]*3,(there(apps),screen[-1800:])
    print("Bestätigen löscht genau die Liste OK",flush=True)
