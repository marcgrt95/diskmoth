"""Native WebKit, CLI, persisted samples and both MCP transports in a disposable archive."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from mcp_client import Client

binary = Path(sys.argv[1]).resolve(strict=True)
assert binary.name == "DiskMoth" and ".build" in binary.parts
os.umask(0o077)
with tempfile.TemporaryDirectory(prefix="diskmoth-load.", dir="/private/tmp") as tmp:
    base = Path(tmp)
    root, home = base/"tree", base/"history"
    root.mkdir()
    home.mkdir()
    os.environ.update(DISKMOTH_HOME=str(home), DISKMOTH_WURZEL=str(root), DISKMOTH_RUHE="0", DISKMOTH_LANGUAGE="en")

    # Missing root must fail before claiming or writing the isolated history.
    invalid = dict(os.environ,DISKMOTH_WURZEL="")
    assert subprocess.run([binary,"--background"],env=invalid,timeout=8).returncode == 2
    assert not list(home.iterdir())

    def cli(*args):
        reply = subprocess.check_output([binary, "agent", *args, "--json"],timeout=30)
        return json.loads(reply)["data"]

    script, output = base/"steps.json", base/"state.txt"
    script.write_text(json.dumps([
        {"wait": 2},
        {"js": "window.storageHealth()"},
        {"wait": 12},
        {"js": "document.getElementById('pulse-menu').click()"},
        {"wait": 1},
        {"js": """const h=board.health, s=h.samples.at(-1);
            if (h.menu && h.samples.length >= 2 && !h.stale && Number.isFinite(s.cpu) &&
                document.querySelector('#pulse-chart') && s.processCount>0)
              document.body.append('NATIVE-LOAD-OK');"""},
        {"js": "if (!board.traces?.health) document.body.append('LIGHT-PAGE-OK'); navigate('system')"},
        {"wait": 2},
        {"js": "if (traceParse(board.traces?.health)?.decision && document.querySelector('.sp-readout')) document.body.append('SYSTEM-PAGE-OK')"},
        {"text": str(output)}, {"quit": True}
    ]))
    # Exercise the real session owner and its child across several samples.
    # Only the artificial project, never a user's checkout, may be attributed.
    tree = root/"Documents/Code-Projekte/sample-load"
    tree.mkdir(parents=True)
    (tree/"out").mkdir()
    os.environ.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
    subprocess.run(["git", "init", "-q", tree], check=True)
    subprocess.run(["git", "-C", tree, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                    "commit", "-qm", "test", "--allow-empty"], check=True)
    with subprocess.Popen([binary, "--skript", script]) as window:
        time.sleep(3)
        job = subprocess.run([binary, "messen", "--wait", "1", "--client", "codex",
                              "--task", "smoke", "--pfad", tree/"out", "--json", "--",
                              sys.executable, "-c", "import time; time.sleep(16)", "private-argument-marker"],
                             cwd=tree, capture_output=True, timeout=50)
        assert window.wait(timeout=45) == 0
    assert job.returncode == 0, job.stderr[:256]
    session = json.loads(job.stdout)["data"]["sessionID"]
    assert "NATIVE-LOAD-OK" in output.read_text()
    assert "LIGHT-PAGE-OK" in output.read_text() and "SYSTEM-PAGE-OK" in output.read_text()
    assert (home/"load-v1.sqlite").is_file()
    report = cli("health")
    current = report["load"]
    assert current["state"] == "current" and 0 <= current["cpuPercent"] <= 100
    assert 0 < current["memoryBytes"] <= current["memoryTotalBytes"]
    assert "clients" in report and "decision" in report
    at = current["at"]
    old = cli("health","--at",str(at))["load"]
    assert old["state"] == "historical" and old["sample"]["at"] == at and old["advice"] == "unknown"
    assert old["sample"]["groups"] and old["sample"]["cpu"] == current["cpuPercent"]
    groups = old["sample"]["groups"]
    assert any(g["kind"] == "session" and g["sessionID"] == session and g["count"] >= 2 and
               g["attribution"] == "session" and g["name"].startswith("Codex · ") for g in groups)
    assert any(g["kind"] == "project" and g["name"] == tree.name for g in groups)
    assert "private-argument-marker" not in json.dumps(old)
    assert cli("health","--at","0")["load"]["state"] == "missing"
    assert cli("preflight")["load"]["at"] == at
    for protocol in ("2025-06-18", "2025-11-25"):
        client = Client(protocol)
        try:
            assert client.tool("health", {"at": at})["load"] == old
            assert client.tool("health", {"days": 7})["load"] == current
            assert client.tool("preflight")["load"]["advice"] == current["advice"]
            for args in ({"at": True}, {"at": -1}, {"at": at,"days": 1}, {"at": int(time.time())+600}):
                assert client.tool("health",args,True)["code"] == "invalid_arguments"
        finally:
            client.close()
    for seconds in ("0", "301", "garbage"):
        result = subprocess.run([binary,"messen","--wait",seconds,"--","/usr/bin/true"],capture_output=True,timeout=5)
        assert result.returncode != 0
    print("Native load timeline, menu preference, CLI and MCP checks passed")
