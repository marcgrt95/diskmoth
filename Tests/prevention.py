"""Separate processes, exclusive fixtures. Never borrow or alter an installed history."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = sys.argv[1]
def fixture(folder):
    folder = Path(folder)
    root = folder/"tree"
    root.mkdir()
    return root, dict(os.environ,DISKMOTH_HOME=str(folder/"history"),DISKMOTH_WURZEL=str(root),
                      GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")

with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-fixtures.") as folder:
    root,env = fixture(folder)
    repo = root/"Documents/Code-Projekte/demo"
    def git(*args):
        subprocess.run(["git",*args],check=True,env=env)
    git("init","-q",repo)
    git("-C",repo,"-c","user.email=test@example.invalid","-c","user.name=test","commit","-qm","fixture","--allow-empty")
    tree = root/"Worktrees/demo/view"
    git("-C",repo,"worktree","add","-q","-b","test",tree)
    (tree/"project.godot").write_text("[application]")
    (tree/"export_presets.cfg").write_text("[preset.0]")
    start = subprocess.run(["/bin/bash","-c",'exec "$@" 3>&1 1>&2',"test",binary,"agent","session","start","--root",tree,
        "--task","display","--variant","debug","--client","codex","--request-id","read","--json"],env=env,capture_output=True,check=True)
    s = json.loads(start.stderr)["data"]
    def op(name,flags,proof=start.stdout,code=0,request="test"):
        p=subprocess.run([binary,"agent","reuse",name,"--session",s["sessionID"],"--request-id",request,
                          "--revision",str(s["revision"]),*flags,"--json"],env=env,input=proof,capture_output=True)
        assert p.returncode==code,(name,p.returncode,p.stdout[:240])
        assert start.stdout.strip() not in p.stdout+p.stderr
        return json.loads(p.stdout)
    flags=["--architecture","arm64","--toolchain","godot-4.4-abcdef"]
    op("capture",flags,proof=b"",code=4)
    op("capture",flags,proof=b"0"*64+b"\n",code=4)
    record=op("capture",flags)["data"]
    assert record["state"]=="captured" and op("capture",flags)["data"]==record
    s["revision"]=record["revision"]
    op("acquire",["--artifact","A_missing","--generation","wrong"],code=4,request="wrong")
    op("release",["--lease","lease_missing"],code=4,request="unknown")
    print("CLI · Nachweis, Wiederholung, falsche Generation und unbekannte Sperre geprüft.",flush=True)
