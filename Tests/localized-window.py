"""Launch a test-only copy of the packaged app, each time with a fresh history."""
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

image = Path(sys.argv[1]).resolve(strict=True)
assert image.suffix == ".dmg" and ".build" in image.parts
with tempfile.TemporaryDirectory(prefix="diskmoth-window.", dir="/private/tmp") as tmp:
    base = Path(tmp)
    mount = base / "image"
    mount.mkdir()
    app = base / "DiskMoth.app"
    sp.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, image], check=True)
    try:
        sp.run(["ditto", mount / app.name, app], check=True)
    finally:
        sp.run(["hdiutil", "detach", mount], check=True)
    sp.run(["codesign", "--verify", "--strict", "--all-architectures", app], check=True)
    exe = app / "Contents/MacOS/DiskMoth"
    for language, label in [("de", "Aufräumen"), ("en", "Clean Up")]:
        root = base / ("tree-" + language)
        history = base / ("history-" + language)
        root.mkdir()
        history.mkdir()
        env = dict(os.environ, DISKMOTH_HOME=str(history), DISKMOTH_WURZEL=str(root),
                   DISKMOTH_LANGUAGE=language)
        output = base / (language + ".txt")
        script = base / (language + ".json")
        script.write_text(json.dumps([
            {"wait": 3},
            {"js": "document.body.append('LANG_' + document.documentElement.lang)"},
            {"text": str(output)},
            {"quit": True}
        ]))
        sp.run([exe, "--background", "--skript", script], env=env, check=True, timeout=50)
        text = output.read_text()
        assert "LANG_" + language in text and label in text, text[:400]
        print(language, "native WebKit window from DMG OK")
