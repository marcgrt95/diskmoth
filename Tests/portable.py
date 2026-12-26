"""A new Mac, an upgraded Mac and a long-lived MCP client. All state is synthetic."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

from mcp_client import Client

binary = Path(sys.argv[1]).resolve()
assert binary.name == "DiskMoth" and ".build" in binary.parts
os.umask(0o077)
with tempfile.TemporaryDirectory(prefix="diskmoth-portable.", dir="/private/tmp") as tmp:
    tree, archive = Path(tmp)/"tree", Path(tmp)/"history"
    tree.mkdir()
    archive.mkdir()
    os.environ.update(DISKMOTH_HOME=str(archive), DISKMOTH_WURZEL=str(tree),
                      GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", DISKMOTH_RUHE="0")

    def command(*args):
        return subprocess.run([binary, *args], check=True, capture_output=True, timeout=60).stdout

    parent = tree/"Arbeit und Freizeit"/"Code"
    root, solo = parent/"Kiosk", tree/"Documents"/"Katalog"
    for folder in (root, solo):
        folder.mkdir(parents=True)
        for args in (["init","-q"],["-c","user.name=Test","-c","user.email=test@example.invalid",
                                   "commit","-qm","fixture","--allow-empty"]):
            subprocess.run(["git","-C",folder,*args], check=True)
    command("erfassen")
    settings = archive/"einstellungen.json"
    client = Client("2025-11-25")
    try:
        # A previous implicit 200 GB setting must not silently stop suggestions on a large drive.
        for saved, expected in [(None,None), ({"target":200},200), ({"target":200_000_000_000},None),
                                ({"target":200_000_000_000,"explicitTarget":True},200_000_000_000),
                                ({"target":0},None)]:
            if saved is not None:
                settings.write_text(json.dumps(saved))
            helper = json.loads(command("assistent","--json"))
            cli = json.loads(command("agent","status","--json"))["data"]
            live = client.tool("status")
            for row in (helper, cli, live):
                assert row.get("target") == expected and row["cleanupMode"] == ("target" if expected else "maximize")
                assert row["recovery"] == helper["recovery"]
            if saved is not None:
                assert json.loads(settings.read_text()) == saved

        def start(folder, key, fail=False):
            return client.tool("session_start", {"root":str(folder),"client":"codex","task":"test","requestID":key}, fail)

        assert start(root, "unselected", True)["code"] == "invalid_root"
        # Model only the delivered UI transaction. Test the actual writer in Nachmessung.swift.
        db = sqlite3.connect(archive/"agent/state.sqlite")
        with db:
            db.execute("CREATE TABLE IF NOT EXISTS project_folders(path TEXT PRIMARY KEY, inode TEXT NOT NULL, birth INTEGER NOT NULL, single INTEGER NOT NULL CHECK(single IN (0,1)))")
            for folder, single in ((parent,0),(solo,1)):
                info = folder.stat()
                db.execute("INSERT INTO project_folders VALUES(?,?,?,?)",(str(folder),str(info.st_ino),int(info.st_birthtime),single))
            db.execute("UPDATE meta SET policyRevision=policyRevision+1")
        # Apple's SQLite keeps the WAL sidecars. Homebrew Python removes them when the
        # last writer closes. Keep this synthetic writer alive to model the app.
        for folder in (root,solo):
            print("MCP",folder.name,flush=True)
            session = start(folder, "selected-" + folder.name)["sessionID"]
            client.tool("session_finish",{"id":session,"outcome":"succeeded"})
        # The path now holds a valid but unrelated checkout.
        solo.rename(tree/"old")
        root.rename(solo)
        assert start(solo, "replaced", True)["code"] == "invalid_root"
        assert client.tool("status")["cleanupMode"] == "maximize"
        db.close()
    finally:
        client.close()
    print("Ziele, unveränderte Einstellungen, Projektwahl und Ordneraustausch in CLI und MCP geprüft.")
