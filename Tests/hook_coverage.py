"""Two real synthetic turns in an archive with no previous receiver errors."""
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import sqlite3
import subprocess
import sys
import tempfile
import time
from contextlib import closing

from mcp_client import Client


def exercise(binary, tree, home):
    root = tree/"Documents/Code-Projekte/demo"
    root.mkdir(parents=True)
    home.mkdir()
    os.environ.update(HOME=str(tree), DISKMOTH_HOME=str(home), DISKMOTH_WURZEL=str(tree),
                      GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
    subprocess.run(["git","init","-q",root],check=True)
    subprocess.run(["git","-C",root,"-c","user.name=Test","-c","user.email=test@example.invalid",
                    "commit","-qm","fixture","--allow-empty"],check=True)
    subprocess.run([binary,"erfassen"],check=True,capture_output=True,timeout=60)
    spec = importlib.util.spec_from_file_location("bridge",Path("Tools/Hooks/bridge.py"))
    bridge = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(bridge)
    bridge.HOME, bridge.ARCHIVE, bridge.BASE, bridge.BINARY = tree,home,home/"hooks-v3",binary
    bridge.ENV = dict(os.environ,PATH="/usr/bin:/bin")
    bridge.BASE.mkdir(mode=0o700,exist_ok=True)
    folder = root/"review/r"
    folder.mkdir(parents=True)
    for n in range(3812):
        (folder/f"probe-{n:04}.txt").touch()
    dbfile = home/"agent/state.sqlite"
    with closing(sqlite3.connect(dbfile.as_uri()+"?mode=ro",uri=True,isolation_level=None)) as db:
        build = plistlib.loads((binary.parents[1]/"Info.plist").read_bytes())["CFBundleVersion"]
        source = Path(__file__).resolve().parents[1] / "Resources" / "Info.plist"
        assert build == plistlib.loads(source.read_bytes())["CFBundleVersion"]
        identity, = db.execute("SELECT archiveID FROM meta").fetchone()
        with (home/"agent/hook-window-v1").open("x") as f:
            json.dump(dict(build=build,archive=identity,since=int(time.time()),counts={}),f)
        for client in ("codex","claude"):
            worker = bridge.Worker()

            def submit(name,tool=None):
                data = dict(hook_event_name=name,session_id="demo-"+client,turn_id="one",cwd=str(root))
                if tool:
                    data.update(tool_use_id=tool,tool_name="Bash",tool_input={"command":"swift build"})
                bridge.receive(client,data)
                worker.drain()
                assert not worker.retry and not list(bridge.BASE.glob("*.json"))

            submit("UserPromptSubmit")
            for key in ("first","second"):
                submit("PreToolUse",key)
                import zlib, base64
                packet, = db.execute("SELECT packet FROM hook_baselines JOIN run_steps USING(stepID) WHERE endedAt IS NULL").fetchone()
                names = json.loads(zlib.decompress(base64.b64decode(json.loads(packet)["fields"]),-15))["paths"]
                assert set(names)=={f"review/r/probe-{i:04}.txt" for i in range(3812)}
                submit("PostToolUseFailure" if client=="claude" and key=="second" else "PostToolUse",key)
            submit("StopFailure" if client=="claude" else "Interrupt")
            assert not worker.live
        data = json.loads(subprocess.check_output([binary,"agent","health","--days","7","--json"]))["data"]
        for c in data["sinceUpdate"]["clients"]:
            assert (c["received"],c["acknowledged"],c["currentSignals"],c["baselineMissing"],c["state"]) == (6,6,4,0,"ok"),c
        assert data["decision"]["queued"] == data["decision"]["acknowledged"] == 12
        assert data["decision"]["state"] == "ok"
        for version in ("2025-11-25","2025-06-18"):
            client = Client(version)
            try:
                reply = client.tool("health",{"days":7})
                for value in (reply,data):
                    value.pop("at",None)
                    value.pop("checkedAt",None)
                assert data == reply
            finally:
                client.close()
        # An older gap must not erase the new window or claim an unbroken history.
        marker=bridge.BASE/"overflow"
        marker.touch(mode=0o600)
        old=int(time.time())-600
        os.utime(marker,(old,old))
        state=json.loads(subprocess.check_output([binary,"agent","health","--days","7","--json"]))["data"]
        assert state["decision"]["priorGap"] and state["decision"]["state"] != "ok"
        assert all(c["state"]=="ok" and c["acknowledged"]==6 for c in state["sinceUpdate"]["clients"])
        assert marker.exists()
    print("Je sechs bestätigte Meldungen und zwei vollständige Werkzeugpaare über CLI und beide MCP-Versionen")


if __name__=="__main__":
    os.umask(0o077)
    binary = Path(sys.argv[1]).resolve(strict=True)
    assert binary.name=="DiskMoth" and ".build" in binary.parts
    with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-coverage.") as tmp:
        exercise(binary,Path(tmp)/"tree",Path(tmp)/"history")
