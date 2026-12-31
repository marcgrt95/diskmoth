"""Drive the real transport in a private fake home. No installed clients or user launch agents."""
import copy
import importlib.util
import io
import json
import os
from pathlib import Path
import sqlite3
import plistlib
import types
import subprocess
import sys
import time

from mcp_client import Client

binary = str(Path(sys.argv[1]).resolve())
base = Path(os.environ["DISKMOTH_HOME"])
tree = Path(os.environ["DISKMOTH_WURZEL"])
assert str(base).startswith("/private/tmp/diskmoth-fixtures.") and base.parent == tree.parent
root = tree / "Documents/Code-Projekte/demo"
os.umask(0o077)


def load(name):
    spec = importlib.util.spec_from_file_location(name,Path("Tools/Hooks")/(name+".py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


bridge = load("bridge")
bridge.HOME = tree
bridge.ARCHIVE = base
bridge.BASE = base / "hooks-v3"

# A newly chosen project parent is active in a running worker. No trust by pathname alone.
custom = tree / "Arbeit" / "Projekte"
checkout = custom / "Nord"
(checkout / ".git").mkdir(parents=True)
assert bridge.workspace(str(checkout)) is None
identity = custom.stat()
with sqlite3.connect(base / "agent/state.sqlite") as fixture:
    fixture.execute("CREATE TABLE IF NOT EXISTS project_folders(path TEXT PRIMARY KEY, inode TEXT NOT NULL, birth INTEGER NOT NULL, single INTEGER NOT NULL CHECK(single IN (0,1)))")
    fixture.execute("INSERT INTO project_folders VALUES(?,?,?,0)",(str(custom),str(identity.st_ino),int(identity.st_birthtime)))
assert bridge.workspace(str(checkout / "Sources")) == checkout
custom.rename(custom.with_name("Alt"))
(checkout / ".git").mkdir(parents=True)
assert bridge.workspace(str(checkout)) is None
with fixture:
    fixture.execute("DELETE FROM project_folders WHERE path=?",(str(custom),))
solo = tree / "Documents" / "Katalog"
(solo / ".git").mkdir(parents=True)
identity = solo.stat()
with fixture:
    fixture.execute("INSERT INTO project_folders VALUES(?,?,?,1)",(str(solo),str(identity.st_ino),int(identity.st_birthtime)))
assert bridge.workspace(str(solo / "Sources")) == solo
assert bridge.workspace(str(checkout)) is None
(solo / ".git").rename(solo / "old")
(solo / "Sources" / ".git").mkdir(parents=True)
assert bridge.workspace(str(solo / "Sources")) is None
with fixture:
    fixture.execute("DELETE FROM project_folders WHERE path=?",(str(solo),))
# Keep the fixture open like the native writer. Non-system SQLite builds can otherwise
# remove the WAL sidecars that a read-only connection on macOS expects to find.
fixture.isolation_level = None

bridge.BASE.mkdir(mode=0o700)
bridge.BINARY = binary
bridge.ENV = dict(HOME=str(tree),PATH="/usr/bin:/bin",DISKMOTH_HOME=str(base),DISKMOTH_WURZEL=str(tree))
installer = load("install")
installer.BASE = tree / ".local/share/diskmoth-hooks"
installer.TARGET = installer.BASE / "bridge-0123456789abcdef0123.py"
db = fixture


def call(op,**args):
    cmd = [binary,"agent",op,"--json"]
    for k,v in args.items():
        cmd.extend(["--"+k,str(v)])
    proc = subprocess.run(cmd,capture_output=True,timeout=20)
    assert proc.returncode==0,(op,proc.stdout[:450],proc.stderr[:450])
    return json.loads(proc.stdout)["data"]


def check(op,**args):
    a = call(op,**args)
    for client in clients:
        b = client.tool(op,args)
        for key in ["checkedAt","at"]:
            a.pop(key,None)
            b.pop(key,None)
        assert a==b,(op,set(k for k in a if b.get(k)!=a[k]))
    if "decision" in a:
        d = a["decision"]
        assert d["schema"]==1 and str(tree) not in json.dumps(d)
        if d["next"]:
            next_op = d["next"]
            assert next_op["effect"]=="read" and next_op["operation"] in ("incidents","run","resolution","reviews","areas","receipt","clones")
            clients[0].tool(next_op["operation"],next_op["args"])
    return a


clients = [Client(v) for v in ("2025-11-25","2025-06-18")]
for client in clients:
    for op,args in (("health",{"days":0}),("health",{"days":31}),("incidents",{"id":"a","from":0}),
                    ("incidents",{"id":"L","focus":"delete"}),("incidents",{"from":4,"to":2})):
        assert client.tool(op,args,True)["code"]=="invalid_arguments"
caps = call("capabilities")
expected_build = plistlib.loads(Path("Resources/Info.plist").read_bytes())["CFBundleVersion"]
assert caps["schema"]==6 and caps["productVersion"]=="5.0" and caps["build"]==expected_build, (caps["build"],expected_build)
if sys.argv[2] >= "3.2":
    providers = check("providers")
    assert len(providers["items"]) == 7
    photo = check("providers",kind="lightroom")["decision"]
    assert photo["appReportedBytes"] == 0 and photo["limitBytes"] == 15000000000
    check("receipt",id=photo["actionID"])
    check("clones")
    assert set(caps["localOnly"]) == {"reuse_acquire","reuse_release","reuse_capture"}
    for c in clients:
        for local in caps["localOnly"]:
            assert c.call("tools/call", {"name":"storage_"+local})["error"]["code"]==-32602
        assert c.tool("providers",{"refresh":True},True)["code"]=="invalid_arguments"
    user=providers["items"][-1]["subjectID"]
    refresh = json.loads(subprocess.check_output([binary,"agent","providers","--id",user,"--refresh","--request-id","local-01","--json"]))["data"]
    for c in clients:
        assert c.tool("refresh_provider",dict(subjectID=user,requestID="local-01")) == refresh
    assert refresh["decision"]["reclaimableBytes"] is None
if sys.argv[2] >= "3.1":
    check("areas",focus="unseen")
    check("resolutions",state="open")
    assert check("reviews",state="blocked")["total"] == 2
    receipt = check("receipt",id="action_trial")
    assert receipt["followUpState"]=="unknown"
    assert sorted(i["state"] for i in receipt["items"])==["refused","removed","unknown"]
incidents = check("incidents",**{"from":1800011210,"to":1800015820})
assert incidents["total"]==2,incidents
series = check("incidents",**{"from":1800100000,"to":1800100060})
assert series["items"][0]["decision"]["pathInterval"]["residualBytes"]==3000000000
for row in incidents["items"]+series["items"]:
    detail = check("incidents",id=row["id"])
    assert detail["decision"]==row["decision"]
    for focus in ("paths","writers","gaps"):
        check("incidents",id=row["id"],focus=focus)

# Activate and undo only against artificial client files. Never invoke launchctl.
def install_round_trip():
    module = load("install")
    module.HOME = tree / "client-fixture"
    module.BASE = module.HOME / "hooks"
    module.BASE.mkdir(parents=True,mode=0o700)
    module.TARGET = module.BASE / ("bridge-"+module.DIGEST+".py")
    module.PLIST = module.HOME / "worker.plist"
    module.FILES = {c:module.HOME/(c+".json") for c in bridge.CLIENTS}
    info = module.HOME / "Applications/DiskMoth.app/Contents/Info.plist"
    info.parent.mkdir(parents=True)
    info.write_bytes(plistlib.dumps({"CFBundleShortVersionString":"5.0","CFBundleVersion":"54","CFBundleIdentifier":"io.github.marcgrt95.diskmoth"}))
    module.client_version = lambda c:(0,179,0) if c=="codex" else (2,1,310)
    jobs = []
    module.subprocess = types.SimpleNamespace(run=lambda args,**kw:jobs.append(args))
    old = dict(type="command",command="echo unrelated")
    previous = {}
    saved = sys.argv
    try:
        for c,p in module.FILES.items():
            previous[c] = dict(type="command",command="/usr/bin/python3 -I -S "+str(module.BASE/("bridge-"+'a'*20+'.py'))+" "+c)
            p.write_text(json.dumps({"hooks":{"Stop":[{"hooks":[old,previous[c]]}]}}))
        sys.argv = ["install","apply","--confirm",module.DIGEST]
        marker = module.HOME / "Library/Application Support/DiskMoth/agent.initialized"
        marker.parent.mkdir(parents=True)
        for state in (None, b"bad", b"a_" + b"z"*32):
            if state is not None:
                marker.write_bytes(state)
            try:
                module.main()
            except SystemExit as error:
                assert "DiskMoth" in str(error)
            else:
                raise AssertionError("fresh archive must have an identity before hook activation")
            assert not jobs and not module.PLIST.exists() and not module.TARGET.exists()
        marker.write_bytes(b"a_" + b"0"*32)
        supported_info = info.read_bytes()
        info.write_bytes(plistlib.dumps(dict(plistlib.loads(supported_info),CFBundleVersion="53")))
        try:
            module.main()
            raise AssertionError("old apps cannot decode the new format")
        except SystemExit as error:
            assert "App-Version" in str(error)
        assert not jobs and not module.PLIST.exists() and not module.TARGET.exists()
        info.write_bytes(supported_info)
        module.main()
        for c,p in module.FILES.items():
            doc = json.loads(p.read_bytes())
            assert "PostToolUse" in doc["hooks"]
            doc["keep"] = True
            p.write_text(json.dumps(doc))
        # Emulate an older enqueue function, keeping the real worker and its job alive.
        prior = module.SOURCE, module.DIGEST, module.TARGET
        initial = {c: json.loads(p.read_bytes()) for c,p in module.FILES.items()}
        job = module.PLIST.read_bytes()
        module.WORKER_SHA = module.hashlib.sha256(module.SOURCE).hexdigest()
        module.SOURCE = module.SOURCE.replace(b"    marker = ARCHIVE", b"    # updated receiver\n    marker = ARCHIVE")
        module.DIGEST = module.hashlib.sha256(module.SOURCE).hexdigest()[:20]
        module.TARGET = module.BASE / ("bridge-"+module.DIGEST+".py")
        sys.argv = ["install","update","--confirm",module.DIGEST]
        # A receiver upgrade needs the new decoder even on a legacy worker.
        info.write_bytes(plistlib.dumps(dict(plistlib.loads(supported_info),CFBundleVersion="53")))
        try:
            module.main()
            raise AssertionError("updating the receiver requires build 54")
        except SystemExit as error:
            assert "App-Version" in str(error)
        assert module.PLIST.read_bytes() == job and not module.TARGET.exists()
        info.write_bytes(supported_info)
        # Mismatched workers must fail closed, without touching either client.
        module.PLIST.write_bytes(plistlib.dumps({"Label":"foreign"}))
        try:
            module.main()
            assert False
        except ValueError:
            pass
        module.PLIST.write_bytes(job)
        assert not module.TARGET.exists()
        assert {c: json.loads(p.read_bytes()) for c,p in module.FILES.items()} == initial

        original_write = module.write
        def fail_second(p,data,expected=None):
            if p == module.FILES["claude"]:
                raise OSError("concurrent change")
            original_write(p,data,expected)
        module.write = fail_second
        try:
            module.main()
            assert False
        except OSError:
            pass
        finally:
            module.write = original_write
        assert {c: json.loads(p.read_bytes()) for c,p in module.FILES.items()} == initial
        module.main()
        installed = {c:p.read_bytes() for c,p in module.FILES.items()}
        module.main()
        assert {c:p.read_bytes() for c,p in module.FILES.items()} == installed
        module.FILES["claude"].write_text(json.dumps(initial["claude"]))
        module.main()
        assert {c:p.read_bytes() for c,p in module.FILES.items()} == installed
        for c,p in module.FILES.items():
            doc = json.loads(p.read_bytes())
            assert doc["keep"] and old in doc["hooks"]["Stop"][0]["hooks"]
            assert all(str(module.TARGET) in doc["hooks"][name][-1]["hooks"][0]["command"]
                       for name in module.EVENTS+module.EXTRA[c])
            doc["keepAfterUpdate"] = True
            p.write_text(json.dumps(doc))
        sys.argv[1] = "undo-update"
        module.client_version = lambda c:(0,0,0)
        info.write_bytes(plistlib.dumps({"CFBundleShortVersionString":"5.1"}))
        module.main()
        assert not (module.BASE/("previous-"+module.DIGEST+".sha256")).exists()
        assert module.PLIST.read_bytes() == job and [j[1] for j in jobs] == ["bootstrap"]
        for c,p in module.FILES.items():
            assert json.loads(p.read_bytes()) == dict(initial[c],keepAfterUpdate=True)
        module.SOURCE, module.DIGEST, module.TARGET = prior
        sys.argv = ["install","rollback","--confirm",module.DIGEST]
        module.main()
        for c,p in module.FILES.items():
            doc = json.loads(p.read_bytes())
            assert doc["keep"] and list(doc["hooks"])==["Stop"]
            assert [h for g in doc["hooks"]["Stop"] for h in g["hooks"]]==[old,previous[c]]
        assert not module.PLIST.exists() and [j[1] for j in jobs]==["bootstrap","bootout"]
    finally:
        sys.argv = saved

install_round_trip()
def complete_clients():
    import tempfile
    from contextlib import closing, ExitStack
    global clients
    saved = bridge.HOME, bridge.ARCHIVE, bridge.BASE, bridge.ENV, os.environ.copy(), clients
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp, ExitStack() as stack:
        try:
            home = Path(tmp)/"history"
            work = Path(tmp)/"tree"
            project = work/"Worktrees/demo/group/branch"
            project.mkdir(parents=True)
            home.mkdir()
            bridge.HOME,bridge.ARCHIVE,bridge.BASE = work,home,home/"hooks-v3"
            os.environ.update(HOME=str(work),DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(work),
                              GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
            bridge.ENV = dict(os.environ)
            subprocess.run(["git","init","-q",project],check=True)
            subprocess.run(["git","-C",project,"-c","user.name=Test","-c","user.email=test@example.invalid",
                            "commit","-qm","fixture","--allow-empty"],check=True)
            subprocess.run([binary,"erfassen"],check=True,capture_output=True,timeout=60)
            bridge.BASE.mkdir(mode=0o700,exist_ok=True)
            directory = project/"review/r"
            directory.mkdir(parents=True)
            for i in range(9400):
                (directory/f"probe-{i:04}.txt").touch()
            store = stack.enter_context(closing(sqlite3.connect(home/"agent/state.sqlite",isolation_level=None)))
            archive, = store.execute("SELECT archiveID FROM meta").fetchone()
            version = plistlib.loads((Path(binary).parents[1]/"Info.plist").read_bytes())["CFBundleVersion"]
            stamp = home/"agent/hook-window-v1"
            with stamp.open("x") as f:
                json.dump(dict(build=str(version),archive=archive,since=int(time.time()),counts={}),f)
            assert stamp.stat().st_mode & 0o777 == 0o600
            worker = bridge.Worker()
            # Exercise the original in-memory worker for one client too.
            source = Path(bridge.__file__).read_text()
            source = source[source.index("def receipt("):source.index("def main():")]
            legacy = dict(vars(bridge))
            exec(source.replace("receiver_workspace(str(root))","workspace(str(root))").replace("grouped=True, ",""),legacy)
            for client in bridge.CLIENTS:
                if client == "claude":
                    worker = legacy["Worker"]()
                def send(event, tool=None):
                    obj = dict(hook_event_name=event,session_id="demo",turn_id="one",cwd=str(project))
                    if tool:
                        obj.update(tool_use_id=tool,tool_name="Bash",tool_input={"command":"swift build"})
                    bridge.receive(client,obj)
                    worker.drain()
                    assert not worker.retry and not list(bridge.BASE.glob("*.json"))
                send("UserPromptSubmit")
                if client == "claude":
                    assert store.execute("SELECT count(*) FROM project_folders WHERE path=?",[str(project)]).fetchone()==(0,)
                for tool in ["X","Y"]:
                    send("PreToolUse",tool)
                    sid, body = store.execute("SELECT stepID,packet FROM hook_baselines JOIN run_steps USING(stepID) WHERE endedAt IS NULL").fetchone()
                    assert json.loads(body)["count"] == 9400 and len(body)<1048576
                    assert store.execute("SELECT coverage FROM run_steps WHERE stepID=?",[sid]).fetchone()==("baseline_missing",)
                    (directory/"probe-0000.txt").write_text(client+tool)
                    send("PostToolUse",tool)
                    assert not store.execute("SELECT 1 FROM hook_baselines").fetchall()
                    assert store.execute("SELECT coverage FROM run_steps WHERE stepID=?",[sid]).fetchone()!=("baseline_missing",)
                    assert store.execute("SELECT change,relativePath FROM output_traces WHERE stepID=?",[sid]).fetchall() == [("overwritten","review/r/probe-0000.txt")]
                send("Stop")
                assert store.execute("""SELECT count(*) FROM run_steps t JOIN runs r ON r.id=t.runID
                    JOIN sessions s ON s.id=r.sessionID WHERE s.client=? AND t.basis='hook' AND t.endedAt IS NOT NULL""",
                    (client,)).fetchone()==(2,)
            clients = [stack.enter_context(closing(Client(v))) for v in ("2025-11-25","2025-06-18")]
            health = check("health",days=7)
            assert health["decision"]["state"]=="ok"
            assert len(health["sinceUpdate"]["clients"])==2
            for c in health["sinceUpdate"]["clients"]:
                assert (c["state"],c["acknowledged"],c["received"],c["currentSignals"],c["baselineMissing"])==("ok",6,6,4,0)
        finally:
            bridge.HOME,bridge.ARCHIVE,bridge.BASE,bridge.ENV,env,clients = saved
            os.environ.clear()
            os.environ.update(env)


complete_clients()

worker = bridge.Worker()
for c in bridge.CLIENTS:
    foreign = dict(type="command",command="echo unrelated")
    data = {"hooks":{"Stop":[dict(hooks=[foreign])]}}
    prior = installer.plan(data,c)
    assert not prior and foreign in data["hooks"]["Stop"][0]["hooks"]
    installer.plan(data,c,prior)
    assert data=={"hooks":{"Stop":[dict(hooks=[foreign])]}}
    builds = root/"builds"
    builds.mkdir(exist_ok=True)
    for cache in [root/"node_modules",root/"game/.godot/imported",root/".build"]:
        cache.mkdir(exist_ok=True,parents=True)
        for i in range(500):
            (cache/str(i)).touch()
    file = builds/"demo.bin"
    file.write_bytes(b"fixture")
    def submit(event, turn="t", tool=None, read=False, drain=True):
        obj = dict(hook_event_name=event,session_id="fake",turn_id=turn,cwd=str(root),prompt="secret prompt")
        if tool:
            obj.update(tool_use_id=tool,tool_name="Read" if read else "Bash",
                       tool_input=dict(command="pytest" if tool in ("wide","widePartial") else "swift build" if tool=="a" else "godot --export-debug macOS builds/demo.bin",token="print-secret"))
        bridge.receive(c,obj)
        for p in bridge.BASE.glob("*.json"):
            assert p.stat().st_size<=65536 and p.stat().st_mode & 0o777==0o600
            assert not any(key in p.read_text() for key in ("secret","--export","tool_input"))
        if drain:
            worker.drain()
            assert not list(bridge.BASE.glob("*.json")),worker.retry
    submit("UserPromptSubmit",drain=False)
    submit("UserPromptSubmit")
    # A formerly truncated review tree must round-trip through the current
    # Python worker and Swift CLI. A damaged envelope cannot create evidence.
    import tempfile
    (root/"review").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root/"review") as large:
        for i in range(1480):
            (Path(large)/("probe-%04d.txt"%i)).touch()
        (Path(large)/"private.mov").touch()
        (Path(large)/"link").symlink_to(root)
        submit("PreToolUse",tool="a",drain=False)
        queued, = bridge.BASE.glob("*.json")
        payload = bridge.read(queued)
        assert payload["excludedLinks"] == 1 and payload["receiver"] == 54
        assert not payload["partial"] and payload["objects"]["count"] >= 1481
        for change in ({"unwanted":"secret"},{"count":2001},{"length":393217},{"checksum":"AA=="},
                       {"fields":"AAAA"},{"ids":""},{"version":2}):
            broken = copy.deepcopy(payload)
            broken["objects"].update(change)
            try:
                bridge.receipt(broken,"receive")
                raise AssertionError("invalid envelope accepted")
            except subprocess.CalledProcessError as e:
                assert e.returncode == 2,e.returncode
        worker.drain()
        assert not queued.exists()
        # The inline baseline now uses one authenticated packet.
        packet = db.execute("SELECT packet FROM hook_baselines JOIN run_steps USING(stepID) WHERE toolKey=?",[payload["toolKey"]]).fetchone()[0]
        assert sum(o["path"].startswith("review/"+Path(large).name+"/") for o in json.loads(packet))==1480
        assert not db.execute("SELECT 1 FROM output_traces JOIN run_steps USING(stepID) WHERE toolKey=?",[payload["toolKey"]]).fetchone()
        (Path(large)/"probe-0000.txt").unlink()
        (Path(large)/"probe-0000.txt").symlink_to(root)
        file.write_bytes(b"new"*10000)
        submit("PostToolUse",tool="a")
        assert db.execute("SELECT coverage FROM run_steps WHERE toolKey=?", [payload["toolKey"]]).fetchone()[0] == "partial"
        assert not db.execute("SELECT 1 FROM hook_events WHERE turnKey=? AND code='baseline_missing'",
                              [payload["turnKey"]]).fetchall()
    with tempfile.TemporaryDirectory(dir=root/"review") as large:
        for i in range(3800):
            (Path(large)/("probe-%04d.txt"%i)).touch()
        submit("PreToolUse",tool="wide",drain=False)
        queued, = bridge.BASE.glob("*.json")
        wide = bridge.read(queued)
        part = bridge.BASE/(wide["objects"]["sample"]+".sample")
        assert not wide["partial"] and part.stat().st_mode & 0o777 == 0o600
        original = part.read_bytes()
        part.write_bytes(original+b" ")
        try:
            bridge.receipt(wide,"receive")
            raise AssertionError("altered snapshot accepted")
        except subprocess.CalledProcessError as e:
            assert e.returncode == 2,e.returncode
        assert not db.execute("SELECT 1 FROM hook_events WHERE eventID=?",[wide["eventID"]]).fetchall()
        assert queued.exists() and not db.execute("SELECT 1 FROM run_steps WHERE toolKey=?",[wide["toolKey"]]).fetchall()
        part.write_bytes(original)
        calls = []
        original_receipt = bridge.receipt
        def count_receipt(event, action, *args, **kwargs):
            result = original_receipt(event, action, *args, **kwargs)
            calls.append((action,result))
            return result
        bridge.receipt = count_receipt
        try:
            worker.drain()
            assert not queued.exists()
            import zlib, base64
            packet = json.loads(db.execute("SELECT packet FROM hook_baselines JOIN run_steps USING(stepID) WHERE toolKey=?",[wide["toolKey"]]).fetchone()[0])
            paths = json.loads(zlib.decompress(base64.b64decode(packet["fields"]),-15))["paths"]
            assert sum(p.startswith("review/"+Path(large).name+"/") for p in paths)==3800
            submit("PostToolUse",tool="wide")
        finally:
            bridge.receipt = original_receipt
        assert calls == [("receive","recorded"),("ack","acknowledged")]*2, calls
        assert not part.exists()
        assert db.execute("SELECT coverage FROM run_steps WHERE toolKey=?",[wide["toolKey"]]).fetchone()[0] != "baseline_missing"
    submit("PreToolUse",tool="b",read=True)
    submit("PostToolUse",tool="b",read=True)
    submit("Stop")
    stopped = (bridge.BASE/"turns").read_bytes()
    submit("SessionEnd")
    submit("SessionEnd",turn=None)
    assert (bridge.BASE/"turns").read_bytes() == stopped
    assert not db.execute("SELECT 1 FROM hook_events WHERE client=? AND code='missing_begin'",(c,)).fetchone()
    assert db.execute("SELECT count(*) FROM hook_events WHERE client=? AND phase='end'",(c,)).fetchone()[0] == 1
    assert db.execute("SELECT count(*) FROM hook_events WHERE code='event_conflict'").fetchone()[0]==0
    submit("PostToolUse",tool="late")
    row = db.execute("SELECT id FROM sessions WHERE client=? AND length(requestID)=64 ORDER BY startedAt DESC",(c,)).fetchall()
    assert len(row)==1,row
    session = row[0][0]
    run = db.execute("SELECT id FROM runs WHERE sessionID=?",(session,)).fetchone()[0]
    details = check("run",id=run)
    assert any(s["change"]=="overwritten" and s["relativePath"]=="builds/demo.bin" for s in details["steps"]),details["steps"]
    assert details["outputCoverage"]["noOutput"]==1
    summary = check("summary",session=session)
    assert len(json.dumps(summary,separators=(",",":"),ensure_ascii=False).encode())<=4096
    assert "builds/demo" not in json.dumps(summary)
    submit("UserPromptSubmit",turn="u")
    submit("PreToolUse",turn="u",tool="one")
    submit("PreToolUse",turn="u",tool="two")
    file.write_bytes(b"conflict"*10000)
    submit("PostToolUse",turn="u",tool="two")
    submit("PostToolUse",turn="u",tool="one")
    submit("Stop",turn="u")
    # A session-only cancellation can close one known open turn, without crossing identities.
    submit("UserPromptSubmit",turn="cancel")
    def end(sid="fake", agent=None, turn=None):
        bridge.receive(c,dict(hook_event_name="SessionEnd",session_id=sid,turn_id=turn,
                              agent_id=agent,cwd=str(root)))
    end("missing")
    end(None)
    end(agent="other")
    assert not list(bridge.BASE.glob("*.json")) and len(worker.live) == 1
    end()
    fallback, = bridge.BASE.glob("*.json")
    event = json.loads(fallback.read_bytes())
    assert event["outcome"]=="cancelled" and event["seq"]==2 and event["turnKey"] in worker.live
    worker.drain()
    assert not worker.live
    end()
    assert not list(bridge.BASE.glob("*.json"))
    submit("UserPromptSubmit",turn=None)
    submit("UserPromptSubmit",turn="parallel")
    end()
    assert len(worker.live) == 2 and not list(bridge.BASE.glob("*.json"))
    submit("Stop",turn="parallel")
    submit("SessionEnd",turn=None)
    assert not worker.live
    states = (bridge.BASE/"turns").read_text()
    assert not any(token in states for token in ("fake","parallel","cancel","secret"))
    submit("SessionEnd",turn="real-missing-session-begin")
    submit("Stop",turn="real-missing-begin")
    assert db.execute("SELECT count(*) FROM hook_events WHERE client=? AND code='missing_begin'",(c,)).fetchone()[0]==2
    # Exercise the stdin receiver, spool, actual Swift receipts, sessions and step store.
    previous_row = db.execute("SELECT max(rowid) FROM hook_events").fetchone()[0]
    def pipe(event, **extra):
        payload = dict(hook_event_name=event,session_id="pipeline",cwd=str(root),**extra)
        if c == "codex":
            payload["turn_id"] = "pipeline"
        stdin, argv = sys.stdin, sys.argv
        try:
            sys.argv = ["bridge",c]
            sys.stdin = types.SimpleNamespace(buffer=io.BytesIO(bridge.encode(payload)))
            bridge.main()
        finally:
            sys.stdin, sys.argv = stdin, argv
        worker.drain()
        assert not list(bridge.BASE.glob("*.json")) and not (bridge.BASE/"overflow").exists()
    pipe("UserPromptSubmit",prompt="secret "*200000)
    inputs = dict(tool_name="Bash",tool_input={"command":"echo secret"})
    pipe("PreToolUse",tool_use_id="real",**inputs)
    def tracking():
        session = db.execute("SELECT sessionID FROM hook_events WHERE rowid>? AND phase='step_begin' LIMIT 1",(previous_row,)).fetchone()[0]
        return next(v["tracking"] for v in call("sessions",project="demo",limit=50)["items"] if v["sessionID"]==session)
    active = tracking()
    assert active["steps"]==active["open"]==1 and active["activity"]=="open",active
    if c == "claude":
        pipe("UserPromptSubmit")
    pipe("PostToolUse",tool_use_id="real",tool_response={"output":"secret "*400000},**inputs)
    if c == "claude":
        pipe("PreToolUse",**inputs)
        pipe("PostToolUseFailure",**inputs)
    done = tracking()
    assert done["open"]==0 and done["completed"]==done["steps"] and done["capture"]=="steps",done
    pipe("Stop")
    events = db.execute("SELECT sessionID,phase,state,code FROM hook_events WHERE rowid>? ORDER BY rowid",
                        (previous_row,)).fetchall()
    assert len(events)==(6 if c=="claude" else 4) and len({e[0] for e in events})==1,events
    assert all(e[2]=="acknowledged" and e[3] in (None,"baseline_missing") for e in events),events
    steps = db.execute("""SELECT k.startedAt,k.endedAt,k.coverage FROM run_steps k JOIN runs r ON k.runID=r.id
                          WHERE r.sessionID=? AND k.basis='hook'""",(events[0][0],)).fetchall()
    assert len(steps)==(2 if c=="claude" else 1) and all(t[1]>=t[0] for t in steps),steps
    if c=="claude":
        assert any(t[2]=="baseline_missing" for t in steps),steps
    assert not worker.live
    # A client loaded new hooks during a turn. Require an authenticated owner for each
    # run, including when a legacy heartbeat covers the exact same root and client.
    old, proof = bridge.execute(["session","start","--client",c,"--root",str(root),"--task","coding",
                                 "--request-id",bridge.uuid.uuid4().hex])
    previous_row = db.execute("SELECT max(rowid) FROM hook_events").fetchone()[0]
    submit("PreToolUse",turn="migrated",tool="unique",read=True)
    mid = tracking()
    assert mid["capture"]=="joined_mid_task" and mid["open"]==1,mid
    submit("PostToolUse",turn="migrated",tool="unique",read=True)
    assert tracking()["completed"]==1
    submit("Stop",turn="migrated")
    bridge.execute(["session","heartbeat","--id",old],proof)
    stale = next(s for s in call("sessions",project="demo",limit=50)["items"] if s["sessionID"]==old)
    assert stale["tracking"]["capture"]=="heartbeat_only" and stale["tracking"]["steps"]==0
    bridge.execute(["session","finish","--id",old,"--outcome","cancelled"],proof)
    # A removed checkout retires the receipt, never the protection.
    submit("UserPromptSubmit",turn="vanished")
    lost = next(iter(worker.live.values()))["session"]
    moved = root.with_name("temporarily-away")
    submit("Stop",turn="vanished",drain=False)
    root.rename(moved)
    try:
        worker.drain()
        assert not list(bridge.BASE.glob("*.json")),worker.retry
        assert db.execute("SELECT state,code FROM hook_events WHERE sessionID=? AND phase='end'",(lost,)).fetchone() == ("ambiguous","root_missing")
        assert db.execute("SELECT endedAt FROM sessions WHERE id=?",(lost,)).fetchone() == (None,)
    finally:
        moved.rename(root)
    worker.live.clear()
    submit("UserPromptSubmit",turn="orphan")
    worker.live.clear()
    submit("PreToolUse",turn="orphan",tool="lost")
    assert not worker.live

# Backlog uses the original posting time even if a worker comes online two days late.
health = check("health",days=7)
recent = health["decision"]["queued"]
assert recent and check("health",days=30)["decision"]["queued"]==recent
event = db.execute("SELECT eventID,occurredAt FROM hook_events WHERE state='acknowledged' AND occurredAt<=? LIMIT 1",
                   (int(time.time()),)).fetchone()
db.execute("UPDATE hook_events SET occurredAt=? WHERE eventID=?",(int(time.time())-172800,event[0]))
assert check("health",days=1)["decision"]["queued"]==recent-1
assert check("health",days=7)["decision"]["queued"]==recent
db.execute("UPDATE hook_events SET occurredAt=? WHERE eventID=?",(event[1],event[0]))
salt = bridge.BASE / "salt"
salt.rename(bridge.BASE / "hold")
assert check("health",days=7)["decision"]["queued"] is None
(bridge.BASE/"hold").rename(salt)
assert all(x["unknownOwner"]>=1 and x["ambiguous"]>=1 for x in health["clients"]),health
# One regular read and one read after joining an ongoing turn, for each client.
reads = db.execute("""SELECT s.client,count(*) FROM sessions s JOIN runs r ON r.sessionID=s.id
                      JOIN run_steps t ON t.runID=r.id WHERE t.basis='hook' AND t.coverage='no_output'
                      GROUP BY s.client""").fetchall()
assert {row[0]:row[1] for row in reads} == {c:2 for c in bridge.CLIENTS},reads
assert health["decision"]["shared"]>=4 and health["decision"]["noOutput"]==2*len(bridge.CLIENTS),health
# Upgrade a schema-3 fixture without optional extensions. A newer store must remain read-only.
for kind in ("missing","wrong","busy","newer","interrupted","ok","schema4"):
    import fcntl
    folder = base.parent / ("upgrade-"+kind)
    (folder/"agent").mkdir(parents=True,mode=0o700)
    path=folder/"agent/state.sqlite"
    with sqlite3.connect(path) as old:
        db.backup(old)
        old.execute("PRAGMA foreign_keys=OFF")
        for table in ("resolution_steps","resolution_plans","resolution_items","resolutions","plan_claims",
                      "search_areas","search_checks","search_exposure","review_decisions","review_cases","review_parts",
                      "action_events","action_readings"):
            old.execute("DROP TABLE IF EXISTS "+table)
        old.execute("INSERT INTO artifacts(id,canonicalPath,generation,kind,purpose,reviewState,lastSeen,retain) VALUES('keep','test','g','test-log','demo','pending',1,'until-review')")
        for table in (() if kind=="schema4" else ("loss_points","loss_roots","loss_intervals","loss_episodes","hook_events","output_traces","run_steps",
                      "run_windows","run_quality","contact_checks","session_identity","run_budgets","build_policy")):
            old.execute("DROP TABLE IF EXISTS "+table)
        old.execute("PRAGMA user_version="+("8" if kind=="newer" else "4" if kind=="schema4" else "3"))
        for state in ("prepared","queued","executing"):
            old.execute("INSERT INTO plans(id,state,revision,result) VALUES(?,?,1,?)",("fixture_"+state,state,"fixture"))
        if kind=="interrupted":
            old.execute("""CREATE TRIGGER stop_migration BEFORE UPDATE OF state ON plans
                           WHEN OLD.state='executing' BEGIN SELECT RAISE(ABORT,'interrupted'); END""")
        prior=old.execute("SELECT id,state FROM sessions ORDER BY id").fetchall()
    if kind!="missing":
        (folder/"agent.initialized").write_text("wrong" if kind=="wrong" else (base/"agent.initialized").read_text())
    with (folder/"agent/owner").open("w") as lock:
        if kind=="busy":
            fcntl.flock(lock,fcntl.LOCK_EX)
        p=subprocess.run([binary,"agent","prepare","--snapshot","s","--candidate","k","--request-id","fake","--json"],
                         env=dict(os.environ,DISKMOTH_HOME=str(folder)),capture_output=True,timeout=15)
        assert p.returncode!=0
        with sqlite3.connect(path) as restored:
            assert restored.execute("PRAGMA user_version").fetchone()[0]=={"newer":8,"ok":6,"schema4":6}.get(kind,3), (kind,p.stdout[:300])
            assert restored.execute("SELECT id,state FROM sessions ORDER BY id").fetchall()==prior
            states = dict(restored.execute("SELECT id,state FROM plans WHERE id LIKE 'fixture_%'"))
            for key,actual in states.items():
                previous=key[8:]
                assert actual==(previous if kind not in ("ok","schema4") else "interrupted" if previous=="executing" else "stale")
            assert restored.execute("PRAGMA integrity_check").fetchone()==("ok",)
            assert not restored.execute("PRAGMA foreign_key_check").fetchall()
            if kind=="interrupted":
                assert not restored.execute("SELECT 1 FROM sqlite_master WHERE name='hook_events'").fetchall()
                restored.execute("DROP TRIGGER stop_migration")
        if kind in ("interrupted","ok","schema4"):
            # Restart after a rollback or a successful commit. Never repeat an old operation.
            subprocess.run([binary,"agent","prepare","--snapshot","s","--candidate","k","--request-id","fake","--json"],
                           env=dict(os.environ,DISKMOTH_HOME=str(folder)),capture_output=True,timeout=15)
            with sqlite3.connect(path) as again:
                assert again.execute("PRAGMA user_version").fetchone()==(6,)
                assert again.execute("SELECT reviewState FROM artifacts WHERE id='keep'").fetchone()==("pending",)
                if sys.argv[2] >= "3.1":
                    assert again.execute("SELECT count(*) FROM plan_claims WHERE planID='p_trial'").fetchone()==(1,)
                assert again.execute("SELECT id,state FROM sessions ORDER BY id").fetchall()==prior
                assert again.execute("SELECT state,revision FROM plans WHERE id='fixture_executing'").fetchone()==("interrupted",2)
                assert again.execute("PRAGMA integrity_check").fetchone()==("ok",)
                assert not again.execute("PRAGMA foreign_key_check").fetchall()
assert not db.execute("PRAGMA foreign_key_check").fetchall()
assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
assert (root.parent/"restart/dirty").read_text()=="changed"
# Pressure and invalid links. No fixture outside this synthetic checkout may be visited.
subprocess.run([binary,"erfassen"],env=bridge.ENV,timeout=60,check=True)
# Only after the first full scan. This checkout and its small output
# did not exist in it. An explicit session lock must still take precedence.
for probeClient in bridge.CLIENTS:
    late = tree/("Documents/Code-Projekte/late-probe-"+probeClient)
    subprocess.run(["git","init","-q",str(late)],env=bridge.ENV,check=True)
    subprocess.run(["git","-C",str(late),"-c","user.name=Test","-c","user.email=test@example.invalid",
                "commit","-qm","fixture","--allow-empty"],env=bridge.ENV,check=True)
    with tempfile.TemporaryDirectory(dir=late) as output:
        sid,proof = bridge.execute(["session","start","--client",probeClient,"--root",str(late),
                                    "--task","coding","--request-id",bridge.uuid.uuid4().hex])
        held = call("check",path=output)["items"][0]
        assert held["dialogStatus"]=="protected" and not held["eligibleForDialog"],held
        assert "session_active" in held["reasons"],held
        bridge.execute(["session","finish","--id",sid,"--outcome","cancelled"],proof)
foreign = tree/"original.mov"
foreign.write_bytes(b"fixture")
(builds/"link").symlink_to(foreign)
(builds/"private.mov").write_bytes(b"fixture")
objects,partial = bridge.index(root,set(),time.monotonic()+1)
assert partial and not any(o["path"].endswith((".mov","link")) for o in objects)
assert bridge.classify(dict(tool_input=dict(command="swift build && rm output")),root)[0]=="unknown"
assert bridge.classify(dict(tool_input=dict(command="swift build -c release")),root)[:2]==("swift","release")
bridge.receive("codex",dict(hook_event_name="UserPromptSubmit",session_id="pressure",turn_id="one",cwd=str(root)))
item = next(bridge.BASE.glob("*.json"))
value = json.loads(item.read_text())
assert call("health")["decision"]["pending"]>=1
assert not call("check",path=str(builds))["items"][0]["eligibleForDialog"]
# Terminal payloads cannot keep the worker retrying forever.
bridge.atomic(bridge.BASE/"bad.json",{})
bad = bridge.Worker()
bad.retry[item] = (1,time.time()+100)
bad.drain()
assert not (bridge.BASE/"bad.json").exists()
assert call("health")["decision"]["transportErrors"]>=1
for i in range(4095):
    value["eventID"]="e"+str(i)
    (bridge.BASE/(str(i)+".json")).write_bytes(bridge.encode(value))
try:
    bridge.receive("codex",dict(hook_event_name="UserPromptSubmit",session_id="pressure",turn_id="two",cwd=str(root)))
    raise AssertionError("queue limit missing")
except bridge.QueueLimit:
    bridge.fault("queue_full","codex")
assert len(list(bridge.BASE.glob("*.json")))==4096 and (bridge.BASE/"overflow").exists()
assert call("health")["decision"]["reasonCode"]=="queue_unreadable"
assert not call("check",path=str(builds))["items"][0]["eligibleForDialog"]
assert foreign.read_bytes()==b"fixture"
for client in clients:
    client.close()
print("Zwei Clients, doppelte, verspätete und vertauschte Ereignisse, Besitzverlust, Pfade, beide MCP-Versionen und CLI geprüft.")
subprocess.run([sys.executable,"-B","Tests/hook_coverage.py",binary],check=True)
