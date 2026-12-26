"""Optional macOS window run. Expects a new empty directory below /private/tmp."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

binary = Path(sys.argv[1]).resolve()
base = Path(sys.argv[2]).resolve()
assert binary.name == "DiskMoth" and ".build" in binary.parts
assert base.parent == Path("/private/tmp") and base.name.startswith("diskmoth-window.")
assert base.stat().st_uid == os.getuid() and not list(base.iterdir())
history, root = base / "history", base / "root"
path = root / "tmp" / ("Prüfung Äpfel und Öl " + "langes Projekt " * 5 + "Ende")
(path / "node_modules").mkdir(parents=True)
with (path / "node_modules/paket.bin").open("wb") as stream:
    for _ in range(204):
        stream.write(os.urandom(1048576))
(root / "Original.mov").write_bytes(b"fixture")
env = dict(os.environ, DISKMOTH_HOME=str(history), DISKMOTH_WURZEL=str(root),
           DISKMOTH_RUHE="0", DISKMOTH_TEST_BESTAETIGEN="0")
script = base / "window.json"
project = root / "Documents/Code-Projekte/Fenster mit Umlauten ÄÖÜ"
project.mkdir(parents=True)
def git(*args):
    subprocess.run(["git","-C",project,*args],env=env,check=True)
git("init","-q")
git("-c","user.name=Test","-c","user.email=test@example.invalid","commit","-qm","init","--allow-empty")
start = subprocess.run(["/bin/bash","-c",'exec "$@" 3>&1 1>&2',"test",binary,"agent","session","start",
    "--client","codex","--task","window","--root",project,"--request-id","window","--json"],
    env=env,capture_output=True,check=True)
session = json.loads(start.stderr)["data"]["sessionID"]
review = project / ("Beleg für lange Ordner " * 6 + ".log")
review.write_text("test")
subprocess.run([binary,"agent","register","--session",session,"--path",review,"--kind","test-log",
                "--purpose","visual-review","--retain","until-review"],env=env,input=start.stdout,check=True)
# The rows of both pages start closed. The visible text only holds what is open.
UNFOLD = {"js":"for(const d of document.querySelectorAll('details.fold'))d.open=true"}
steps = [
    {"wait": 3}, {"width": 760}, {"js":"document.querySelector('[data-page=history]').click()"}, UNFOLD, {"wait": 1}, {"text":str(base/"live.txt")},
    {"js":"const mode=document.querySelector('#reserve-mode');mode.value='150';mode.dispatchEvent(new Event('change',{bubbles:true}))"},
    {"wait":1}, {"js": "document.querySelector('[data-page=projects]').click()"},
    {"wait": 1}, {"js":"document.querySelector('[data-action=completeReview]')?.focus()"},
    {"snapshot":str(base/"session.png")}, {"text":str(base/"session.txt")},
    {"js":"document.querySelector('[data-action=completeReview]')?.click()"},
    {"wait":1}, {"js": "document.querySelector('[data-page=measures]').click()"},
    {"wait": 2}, UNFOLD, {"js": "document.querySelector('.bundle-open')?.click()"},
    {"js": "const d=document.querySelector('.rule-editor'); if(d){d.open=true;d.querySelector('input').focus();d.scrollIntoView({block:'center'})}"},
    {"snapshot": str(base/"panel.png")}, {"text": str(base/"panel.txt")}, {"wait": 62}, {"quit": True}
]
# First verify that a queued request alone cannot open a sheet. Then click the actual checklist.
choose = {"js":"""window.choosePlan=setInterval(()=>{
  const b=document.querySelector('[data-action="openPending"]:not([disabled])');
  if(!b || !b.isConnected || !document.hasFocus()){window.readySince=null; return;}
  if(!window.readySince)window.readySince=performance.now();
  if(performance.now()-window.readySince<1800)return;
  clearInterval(window.choosePlan);
  b.click(); b.click();
},150)"""}
steps.insert(-2,choose)
script.write_text(json.dumps(steps))


def call(*args):
    response = subprocess.run([binary, "agent", *args, "--json"], env=env, capture_output=True, timeout=30)
    value = json.loads(response.stdout)
    assert value["ok"], value
    return value["data"]


def wait(query, accept, limit=36):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        value = query()
        if accept(value):
            return value
        time.sleep(0.5)
    raise RuntimeError(value)


def window(confirm):
    if confirm:
        script.write_text(json.dumps([{"wait": 3},{"js":"document.querySelector('[data-page=measures]').click()"},
            {"wait":1},UNFOLD,{"wait":1},{"text":str(base/"inbox.txt")},choose,{"wait":110},{"quit":True}]))
    env["DISKMOTH_TEST_ESCAPE"] = "0" if confirm else "1"
    env["DISKMOTH_TEST_BESTAETIGEN"] = "1" if confirm else "0"
    app = subprocess.Popen([binary, "--skript", script], env=env)
    try:
        wait(lambda: call("status"), lambda d: d["evidence"]["state"] == "current" and d["count"] == 1 and d["cursor"])
        if not confirm:
            wait(lambda: (base/"panel.png").exists(), bool)
            live = (base/"live.txt").read_text()
            assert "Aufgaben im Verlauf" in live and "Speicherziel" in live and "window" in live, live[:600]
            assert call("status")["target"] == 150_000_000_000
            assert "Abnahme abschließen" in (base/"session.txt").read_text()
            assert call("status")["pendingReview"] == 0
            assert review.read_text() == "test"
            job = call("refresh")
            result = wait(lambda: call("job", "--id", job["jobID"]), lambda d: d["final"])
            assert result["state"] == "completed", result
            for op, flags in [("duplicates", ["--refresh"]), ("investigate", ["--from", str(int(time.time())-600),
                    "--to", str(int(time.time())-1), "--fresh"])]:
                job = call(op, "--project", project.name, *flags)
                result = wait(lambda: call("job", "--id", job["jobID"]), lambda d: d["final"])
                assert result["state"] == "completed" and result["type"] == op, result
                assert not result["result"].get("items"), "active session"
                print(op, result["state"], "aktive Session geschützt", flush=True)
        else:
            wait(lambda: (base/"inbox.txt").exists(), bool)
            receipt = (base/"inbox.txt").read_text()
            assert "Ergebnisse abnehmen" in receipt and "window" in receipt, receipt[:600]
            assert call("preflight")["mode"] == "Coding"
        data = call("candidates")
        candidate = data["items"][0]
        assert Path(candidate["path"]).samefile(path)
        plan = call("prepare", "--snapshot", data["snapshot"], "--request-id", "test-" + str(confirm),
                    "--candidate", candidate["candidateId"])
        id_ = plan["planID"]
        assert call("dialog", "--id", id_)["state"] == "queued"
        assert call("dialog", "--id", id_)["awaitingUserOpen"]
        time.sleep(0.65)
        assert call("result","--id",id_)["state"]=="queued" and path.exists()
        result = wait(lambda: call("result", "--id", id_), lambda d: d["final"], 96 if confirm else 54)
        print(result["state"], "Ziele", len(result["removed"]), "Messung", result["settledAt"] is not None, flush=True)
        assert result["state"] == ("completed" if confirm else "cancelled"), result
        assert path.exists() != confirm and (root/"Original.mov").read_bytes() == b"fixture"
        receipt=call("receipt","--id",result["actionID"])
        assert len(receipt["items"])==1
        events=[e["state"] for e in receipt["items"][0]["events"]]
        assert events==(["offered","confirmed","started","removed"] if confirm else ["offered","declined"]),events
        if confirm:
            assert [r["phase"] for r in receipt["readings"]]==["before","after","first","short"]
            assert len(result["removed"]) == 1 and result["settledAt"] and result["freeDelta"] is not None
        else:
            assert (history/"dialog.png").exists()
        return id_
    finally:
        if app.poll() is None:
            app.terminate()
        app.wait(timeout=10)


assert call("status")["openSessions"] == 1
assert call("status")["pendingReview"] == 1
cancelled_id = window(False)
subprocess.run([binary,"agent","session","finish","--id",session,"--outcome","succeeded"],
               env=env,input=start.stdout,stdout=subprocess.DEVNULL,check=True)
window(True)
assert call("result", "--id", cancelled_id)["state"] == "cancelled"

# Verify real WebKit -> Swift -> WebKit selection state across close/reopen.
now = int(time.time())
period = [now - 600, now - 60]
def select_step(action):
    return {"js": "window.webkit.messageHandlers.storage.postMessage(" +
            json.dumps({"action":action,"value":period}) + ")"}

steps = [{"wait":2},
         {"js":"const update = window.storageUpdate; window.storageUpdate = (b,...args) => { window.observed=b.selection || null; update(b,...args); }"}]
for action in ["preview", "select"]:
    steps += [select_step(action), {"wait":1},
              {"js":"document.title = JSON.stringify(window.observed)"},
              {"visible":False}, {"wait":0.5}, {"visible":True}, {"wait":1},
              {"js":"document.getElementById('title').textContent = document.title + '|' + JSON.stringify(window.observed)"},
              {"text":str(base / (action + ".txt"))}]
script.write_text(json.dumps(steps + [{"quit":True}]))
subprocess.run([binary, "--skript", script],env=env,timeout=35,check=True)
value = json.dumps(period,separators=(",",":"))
for action, expected in [("preview","null"), ("select",value)]:
    output = (base / (action + ".txt")).read_text()
    assert value + "|" + expected in output, output[:240]
print("Automatische Vorschau endet beim Schließen, manuelle Auswahl bleibt erhalten.")

# A pending Git lookup must resume from disk, including with the window
# closed. No fresh scan, dialog or storage mutation should be necessary.
broken = root/"Documents/Code-Projekte/defektes-projekt"
(broken/"dist").mkdir(parents=True)
(broken/".git").write_text("invalid")
(broken/"dist/sample.bin").write_bytes(b"fixture")
subprocess.run([binary,"erfassen"],env=env,timeout=60,check=True)
initial = call("quality")
progress = initial["gitProgress"]
assert progress["pending"] == 1,progress
assert call("quality")["gitProgress"] == progress
for index in [1,2]:
    script.write_text(json.dumps([{"visible":False},{"wait":5},{"quit":True}]))
    subprocess.run([binary,"--skript",script],env=env,timeout=24,check=True)
    data = call("quality")
    current = data["gitProgress"]
    assert data["scanAt"] == initial["scanAt"] and current["revision"] == progress["revision"]+index,current
    assert current["pending"] == 2-index and current["unavailable"] == progress["unavailable"]+index-1,current
assert (broken/"dist/sample.bin").read_bytes() == b"fixture"
print("Git-Prüfung nach zwei Neustarts ohne erneuten Vollscan abgeschlossen. Defektes Projekt bleibt geschützt.")

# The capacity sampler must keep working when the agent schema is too new.
import sqlite3
with sqlite3.connect(history/"agent/state.sqlite") as db:
    db.execute("PRAGMA user_version=99")
timeline = history/"timeline.lzfse"
before = timeline.stat().st_mtime_ns
script.write_text(json.dumps([{"wait": 4}, {"quit": True}]))
subprocess.run([binary, "--skript", script],env=env,timeout=18,check=True)
assert timeline.stat().st_mtime_ns > before
assert call("status")["count"] is None
assert (root/"Original.mov").read_bytes() == b"fixture"
print("Messung trotz inkompatiblem Schema, Löschen gesperrt.")
