"""Only launch a development build with a new, synthetic timeline and scan root."""
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time

app = Path(sys.argv[1]).resolve(strict=True)
assert ".build" in app.parts and app.name == "DiskMoth"
with tempfile.TemporaryDirectory(prefix="diskmoth-gaps.", dir="/private/tmp") as tmp:
    base = Path(tmp)
    root, home = base / "tree", base / "history"
    root.mkdir()
    home.mkdir()
    env = dict(os.environ, DISKMOTH_HOME=str(home), DISKMOTH_WURZEL=str(root), DISKMOTH_RUHE="0", DISKMOTH_LANGUAGE="en")
    now = int(time.time())
    seed = [{"at": now - age, "free": size * 10**9, "writers": []}
            for age, size in [(1250, 94), (1235, 95), (830, 92), (815, 93)]]
    sp.run(["swift", "-e", """
import Foundation
let data = FileHandle.standardInput.readDataToEndOfFile()
let out = try (data as NSData).compressed(using: .lzfse)
try (out as Data).write(to: URL(fileURLWithPath:CommandLine.arguments[1]))
""", home / "timeline.lzfse"], input=json.dumps(seed).encode(), check=True, env=env)
    script = base / "steps.json"
    output = base / "check.txt"
    script.write_text(json.dumps([
        {"wait": 4},
        {"js": "document.querySelector('.compass-spark').click()"},
        {"wait": 1},
        {"js": """document.getElementById('measurement-gaps').open = true;
            document.body.append('BRIDGES=' + document.querySelectorAll('#plot .gap-bridge').length)"""},
        {"text": str(output)},
        {"quit": True}
    ]))
    sp.run([app, "--skript", script], check=True, env=env, timeout=60)
    content = output.read_text()
    assert "BRIDGES=2" in content and "6 min 45 s" in content and "−3 GB" in content, content[-600:]
    report = json.loads(sp.check_output([app, "diagnose", "--json"], env=env, timeout=60))
    gaps = report["diagnosis"]["measurementGaps"]
    assert gaps[0]["freeChange"] == -3000000000 and "evidence" not in gaps[0]
    assert gaps[1]["evidence"]["reason"] == "restart"
    assert report["diagnosis"]["gapSeconds"] == sum(g["to"]-g["from"] for g in gaps)
    print("Native WebKit, app restart, legacy timeline and CLI agree")
