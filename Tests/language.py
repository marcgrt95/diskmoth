"""Verify the bundled catalog and both CLI presentations without touching real history."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

exe = Path(sys.argv[1]).resolve()
assert exe.name == "DiskMoth" and ".build" in exe.parts
resources = exe.parents[1] / "Resources"
catalog = json.loads((resources / "English.json").read_text())
for source, target in catalog.items():
    assert target.strip() and not re.search(r'[<>]', target), source
    for pattern in (r"\{\w*\}", r"%\.\df", r"--[a-z-]+"):
        def slots(text):
            return sorted(re.findall(pattern, text))
        assert slots(source) == slots(target), (source, target)
panel = (resources / "panel.js").read_text()
for string in re.findall(r'translateUI\(("(?:\\.|[^"\\])*")', panel):
    assert json.loads(string) in catalog, string
for key in ("Abbrechen", "Endgültig löschen", "Speicherziel", "Aufräumen", "Daten löschen und zurücksetzen"):
    assert key in catalog
assert catalog["Abbrechen"] == "Cancel" and catalog["Endgültig löschen"] == "Delete permanently"

with tempfile.TemporaryDirectory(prefix="diskmoth-language.",dir="/private/tmp") as tmp:
    root = Path(tmp)/"tree"
    root.mkdir()
    name = "Prüfen-{0}-🚀"
    for lang in ("en","de"):
        home = Path(tmp) / ("history-" + lang)
        home.mkdir()
        env = dict(os.environ, DISKMOTH_HOME=str(home), DISKMOTH_WURZEL=str(root), DISKMOTH_LANGUAGE=lang)
        def run(*args,code=0):
            p = subprocess.run([exe,*args],capture_output=True,env=env,timeout=30,text=True)
            assert p.returncode == code, p.stderr
            return p.stderr if code else p.stdout
        assert ("terminal diagnostics" if lang=="en" else "Diagnose im Terminal") in run("--help")
        error = run(name,code=2)
        assert name in error and ("Unknown command" if lang=="en" else "Unbekannter Befehl") in error
        assert "loeschpruefung" in run("help")
        assert not list(home.iterdir())
        intervals = []
        for day in ("13.01.", "01/13"):
            report = json.loads(run("diagnose", "--von", day + " 12:45", "--bis", day + " 13:15", "--json"))
            assert report["to"] - report["from"] == 1800
            intervals.append(report["from"])
        assert intervals[0] == intervals[1]
print("DE/EN: placeholders, CLI examples, error handling and literal values OK")
