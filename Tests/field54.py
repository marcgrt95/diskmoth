"""One disposable archive. Exercise both real hook transports and current CLI projections."""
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
        for client in b.CLIENTS:
            def send(event, key=None, cmd=None):
                obj = dict(hook_event_name=event,session_id=client,turn_id="one",cwd=str(project))
                if key:
                    obj.update(tool_use_id=key,tool_name="Bash",tool_input={"command":cmd})
                b.receive(client,obj)
                worker.drain()
                assert not worker.retry and not list(b.BASE.glob("*.json")), (event,key)
            send("UserPromptSubmit")
            for i in range(12):
                key = client+str(i)
                rel = "builds/"+key+".bin"
                cmd = "swiftc file.swift -o "+rel
                send("PreToolUse",key,cmd)
                assert db.execute("SELECT COUNT(*) FROM hook_baselines").fetchone()==(1,)
                (project/rel).write_bytes(b"x"*4096)
                send("PostToolUse",key,cmd)
                assert db.execute("""SELECT coverage,change,relation FROM run_steps JOIN output_traces USING(stepID)
                    WHERE relativePath=?""",(rel,)).fetchall()==[("exact","created","exact")],key
            send("PreToolUse","reader","pwd")
            send("PostToolUse","reader","pwd")
            send("PreToolUse","mismatch","swiftc file.swift -o builds/x.bin")
            send("PostToolUse","mismatch","swiftc file.swift -o builds/y.bin")
            send("Stop")
            assert db.execute("SELECT count(*) FROM hook_baselines").fetchone()==(0,)
            counts = dict(db.execute("""SELECT coverage,count(*) FROM run_steps t JOIN runs r ON r.id=t.runID
                    JOIN sessions s ON s.id=r.sessionID WHERE s.client=? AND t.basis='hook'
                    AND t.endedAt IS NOT NULL GROUP BY coverage""",(client,)))
            assert counts==dict(exact=12,no_output=1,baseline_missing=1),counts

        for outcome in ("succeeded","failed"):
            sid,secret = b.execute(["session","start","--client","codex","--task","test","--root",str(project),
                                    "--request-id","fixture-"+outcome])
            output = project/"builds"/(outcome+".bin")
            output.write_bytes(b"file")
            call("agent","register","--session",sid,"--kind","test-export","--path",str(output),
                 "--purpose","reproducible-v1","--retain","until-finish",proof=secret)
            data = call("agent","session","finish","--id",sid,"--outcome",outcome,proof=secret)["data"]
            hints = data["projectHandoff"]
            if outcome=="succeeded":
                assert len(hints)==1 and hints[0]["basis"]=="completed_declaration", hints
                assert hints[0]["next"]=="project_review" and str(output) not in json.dumps(hints)
            else:
                assert hints==[],hints
    subprocess.run([binary,"erfassen"],check=True,capture_output=True,timeout=60)
    quick = call("assistent","--top")
    assert len(quick["dialog"])<=5 and quick["scope"]
    top = quick["priorities"]
    assert top["grantsDeletion"] is False and len(top["items"])<=5
    assert [r["allocatedBytes"] for r in top["items"]]==sorted(
        [r["allocatedBytes"] for r in top["items"]],reverse=True)
    assert call("agent","status")["data"]["priorities"]==top
    assert call("assistent")["priorities"]==top
    print("24/24 directed files exact, 2 reads, 2 mismatches, finish policy and summary parity")
