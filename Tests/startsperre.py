"""The app starts while another process holds the job store, as the hooks of many sessions do under load.

It has to say so, take the store by itself once it is free and take the message back. The same for a store
that is held later on. Everything in a folder of its own.
"""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

os.umask(0o077)
app = Path(sys.argv[1]).resolve()
assert ".build" in app.parts
TAKEN = "belegt gerade den Speicher für Aufträge"
NOTES = ("nicht auf deine Aufträge zugreifen","Messwerte für den nächsten Vergleich nicht speichern","ob gelöschte Inhalte wieder da sind","die offenen Aufgaben nicht prüfen")

with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-startsperre.") as tmp:
    base = Path(tmp)
    root, home, steps, seen = base/"root", base/"history", base/"steps.json", base/"seen.txt"
    root.mkdir()
    (root/"Original.mov").write_bytes(b"fixture")
    env = dict(os.environ,DISKMOTH_HOME=str(home),DISKMOTH_WURZEL=str(root),DISKMOTH_RUHE="0")

    def text(): return seen.read_text() if seen.exists() else ""
    def until(what,seconds,process,note):
        end = time.monotonic()+seconds
        while time.monotonic()<end and process.poll() is None:
            if what(): return
            time.sleep(.2)
        raise AssertionError((note,process.poll(),owner(),text()[:900]))
    def owner():
        path = home/"agent/owner"
        return path.read_text() if path.exists() else ""
    def hold():
        fd = os.open(home/"agent",os.O_RDONLY | os.O_DIRECTORY)
        fcntl.flock(fd,fcntl.LOCK_EX)
        return fd

    steps.write_text(json.dumps([{"wait":4},{"quit":True}]))
    subprocess.run([app,"--skript",steps],env=env,timeout=60,check=True,stdout=subprocess.DEVNULL)
    before = owner()
    assert before

    steps.write_text(json.dumps([{"wait":1},{"text":str(seen)}]*600+[{"quit":True}]))
    lock = hold()
    process = subprocess.Popen([app,"--skript",steps],env=env,stdout=subprocess.DEVNULL)
    mine = f"/{process.pid}"
    try:
        until(lambda: TAKEN in text(),45,process,"Hinweis fehlt")
        time.sleep(6)
        assert owner()==before and TAKEN in text(),"mehrere Versuche, weiter gesperrt"
        os.close(lock)
        until(lambda: owner().endswith(mine),60,process,"Auftragsspeicher nicht übernommen")
        until(lambda: text() and TAKEN not in text(),40,process,"Hinweis bleibt stehen")
        def refresh():
            p = subprocess.run([app,"agent","refresh","--json"],env=env,capture_output=True,timeout=30)
            return json.loads(p.stdout)
        until(lambda: refresh()["ok"],40,process,"Auftrag nicht angenommen")
        print("Start bei belegtem Auftragsspeicher: Hinweis, eigene Übernahme, Auftrag angenommen.",flush=True)

        lock = hold()
        until(lambda: any(x in text() for x in NOTES),60,process,"Sperre im Betrieb nicht gemeldet")
        os.close(lock)
        until(lambda: not any(x in text() for x in (TAKEN,*NOTES)),100,process,"Hinweis bleibt nach der Freigabe")
        assert owner().endswith(mine) and (root/"Original.mov").read_bytes()==b"fixture"
        print("Sperre im Betrieb: gemeldet und nach der Freigabe zurückgenommen.",flush=True)
    finally:
        if process.poll() is None: process.terminate()
        process.wait(20)
