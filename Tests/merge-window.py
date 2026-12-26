"""Real window, real dialog, artificial files. Escape leaves everything untouched, the button merges."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

os.umask(0o077)
app = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-merge-window.") as tmp:
    base = Path(tmp)
    root, home = base/"root", base/"history"
    env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),
               DISKMOTH_RUHE="0",GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
    data = os.urandom(48*1024*1024)
    files = []
    for name in ("alpha","beta","gamma"):
        repo = root/"Documents/Code-Projekte"/name
        (repo/"build").mkdir(parents=True)
        (repo/".gitignore").write_text("build/\n")
        for args in (["init","-q"],["add",".gitignore"],
                     ["-c","user.email=test@example.invalid","-c","user.name=Test","commit","-qm","base"]):
            subprocess.run(["/usr/bin/git","-C",repo,*args],check=True,env=env)
        file = repo/"build/data.bin"
        file.write_bytes(data)
        files.append(file)
    subprocess.run([app,"erfassen"],env=env,check=True,capture_output=True)
    def cli(*args):
        p = subprocess.run([app,"agent",*args,"--json"],env=env,capture_output=True,timeout=45)
        assert p.returncode==0,(args,p.stdout[:300],p.stderr[:200])
        return json.loads(p.stdout)["data"]
    ready = cli("clones")
    assert ready["decision"]["state"]=="ready" and ready["decision"]["count"]==2,ready
    inode = [f.stat().st_ino for f in files]
    for mode in ("escape","confirm"):
        steps = [{"wait":3},{"js":"document.querySelector('[data-page=measures]').click()"},{"wait":2},
                 {"js":"""window.chooseMerge=setInterval(()=>{
                   const b=document.querySelector('[data-action=mergeTwins]');
                   if(!b||!b.isConnected)return;
                   clearInterval(window.chooseMerge);b.focus();b.click();
                 },150)"""},{"wait":12 if mode=="escape" else 27},
                 {"js":"for(const d of document.querySelectorAll('details.fold'))d.open=true"},{"wait":1},{"text":str(base/"screen.txt")},{"quit":True}]
        (base/"steps.json").write_text(json.dumps(steps))
        subprocess.run([app,"--skript",base/"steps.json"],env=dict(env,DISKMOTH_TEST_ZUSAMMENLEGEN=mode),check=True,timeout=90)
        screen = (base/"screen.txt").read_text()
        dialog = home/("dialog-"+mode+".txt")
        assert dialog.exists(),screen[-1600:]
        words = dialog.read_text()
        # Exactly the replaced files are listed, each with its full path.
        assert words.startswith("2 gleiche Dateien zusammenlegen?") and words.count("/build/data.bin")==2,words
        assert "Ist dort ein Block defekt" in words and words.endswith("Abbrechen\n\nZusammenlegen"),words
        assert all(hashlib.sha256(f.read_bytes()).digest()==hashlib.sha256(data).digest() for f in files)
        changed = sum(f.stat().st_ino!=i for f,i in zip(files,inode))
        assert changed==(0 if mode=="escape" else 2),(mode,changed,screen[-1600:])
        if mode=="escape": assert "Ohne Löschen" in screen or "OHNE LÖSCHEN" in screen,screen[:900]
        print(mode,"OK",flush=True)
    result = cli("clones")
    assert result["decision"]["state"]=="empty" and result["lastResult"]["count"]==2,result
    receipt = cli("receipt","--id",result["lastResult"]["actionID"])
    assert receipt["decision"]["count"]==2 and [r["phase"] for r in receipt["readings"]][:2]==["before","after"],receipt
    assert not list((home/"ablage").iterdir())
    assert "zusammengelegt" in screen,screen[:1200]
    print("Quittung und leere Ablage OK")
