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
        {"text": str(output)}, {"quit": True}
    ]))
    subprocess.run([binary, "--skript", script],check=True,timeout=60)
    assert "NATIVE-LOAD-OK" in output.read_text()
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
