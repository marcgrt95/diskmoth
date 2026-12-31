"""Eight identical steps, retained WAL. Limit 20% of the 2,130,072-byte baseline."""
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import closing

binary = Path(sys.argv[1]).resolve()
assert ".build" in binary.parts and binary.name == "DiskMoth"
os.umask(0o077)


def call(*args, proof=b""):
    data = subprocess.run([binary,*args,"--json"],input=proof,check=True,capture_output=True,timeout=60)
    return json.loads(data.stdout)


with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="dm-field.") as tmp:
    tree,archive = Path(tmp)/"tree",Path(tmp)/"history"
    project = tree/"Documents/Code-Projekte/demo"
    project.mkdir(parents=True)
    archive.mkdir()
    os.environ.update(HOME=str(tree),DISKMOTH_HOME=str(archive),DISKMOTH_WURZEL=str(tree),
                      GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1",DISKMOTH_RUHE="0")
    subprocess.run(["git","init","-q",project],check=True)
    subprocess.run(["git","-C",project,"-c","user.name=Test","-c","user.email=test@example.invalid",
                    "commit","-qm","fixture","--allow-empty"],check=True)
    subprocess.run([binary,"erfassen"],check=True,capture_output=True,timeout=60)
    spec = importlib.util.spec_from_file_location("bridge",Path("Tools/Hooks/bridge.py"))
    b = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(b)
    b.HOME,b.ARCHIVE,b.BASE,b.BINARY,b.ENV = tree,archive,archive/"hooks-v3",binary,dict(os.environ)
    b.BASE.mkdir(mode=0o700,exist_ok=True)
    worker = b.Worker()
    (project/"builds").mkdir()
    with closing(sqlite3.connect(archive/"agent/state.sqlite",isolation_level=None)) as db:
        client = "codex"
        d = project/"review/probe"
        d.mkdir(parents=True)
        for i in range(3812):
            (d/f"probe-{i:04d}.txt").touch()
        def send(event, key=None, cmd=None):
            obj = dict(hook_event_name=event,session_id=client,turn_id="one",cwd=str(project))
            if key:
                obj.update(tool_use_id=key,tool_name="Bash",tool_input={"command":cmd})
            b.receive(client,obj)
            worker.drain()
            assert not worker.retry and not list(b.BASE.glob("*.json")), (event,key)
        send("UserPromptSubmit")
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
        db.execute("BEGIN")
        db.execute("SELECT COUNT(*) FROM run_steps").fetchone()
        wal = archive/"agent/state.sqlite-wal"
        start = wal.stat().st_size
        for i in range(8):
            path = f"builds/out-{i}.bin"
            cmd = "swiftc a.swift -o "+path if i%2 else "ls builds"
            send("PreToolUse",f"key{i}",cmd)
            if i%2:
                (project/path).write_bytes(b"test"*8192)
            send("PostToolUse",f"key{i}",cmd)
        delta = wal.stat().st_size-start
        db.rollback()
        result = dict(db.execute("SELECT coverage,count(*) FROM run_steps WHERE basis='hook' AND endedAt IS NOT NULL GROUP BY coverage"))
        print("WAL",delta,"page",db.execute("PRAGMA page_size").fetchone(),result)
        assert result == dict(exact=4,no_output=4)
        assert db.execute("SELECT count(*) FROM hook_events WHERE state='acknowledged' AND phase LIKE 'step_%'").fetchone()==(16,)
        assert db.execute("PRAGMA quick_check").fetchone()==("ok",)
        send("Stop")
        assert delta <= 426014,delta
