#!/usr/bin/env python3
"""Vom Projektstamm starten. Ausgaben als JSON-Liste über stdin melden, dann EOF."""
# Ab 3.2 liefert agent preflight --session eine getrennte Prognose und Exportprüfung.
# Für display-v1 erklärt Docs/analysis.md die drei Besitzeraufrufe und den Heartbeat.
import json
import os
from pathlib import Path
import subprocess
import sys
import threading
import uuid

binary = os.environ.get("DISKMOTH_BIN", Path.home() / "Applications/DiskMoth.app/Contents/MacOS/DiskMoth")
root = Path.cwd()
task = sys.argv[1] if len(sys.argv) > 1 else "visual-review"
variant = sys.argv[2] if len(sys.argv) > 2 else "unknown"

# Die anonyme Pipe auf fd 3 endet nur im lokalen Python-Prozess.
# Das Argument nach -c bleibt konstant. Keine Nutzdaten in Shell-Code einsetzen.
start = subprocess.run(["/bin/bash", "-c", 'exec "$@" 3>&1 1>&2', "diskmoth", binary, "agent",
    "session", "start", "--client", "claude", "--task", task, "--variant", variant, "--request-id", uuid.uuid4().hex,
    "--root", root, "--json"], capture_output=True)
if start.returncode:
    sys.exit(start.stderr.decode())
data = json.loads(start.stderr)["data"]
session = data["sessionID"]
plan = data.get("preflight") or {}
if plan:
    print("DiskMoth", plan["next"], "· Budget in Bytes", plan.get("availableForJob", "offen"), file=sys.stderr)
    if plan.get("reuse"):
        print("Vorhandene Builds prüfen. Details über agent preflight --session", session, file=sys.stderr)
print(session, file=sys.stderr, flush=True)
done = threading.Event()


def call(*args, batch=b""):
    result = subprocess.run([binary, "agent", *args, "--json"], input=start.stdout + batch,
                            capture_output=True, timeout=90)
    message = json.loads(result.stdout)
    if not message["ok"]:
        raise RuntimeError(message["error"]["code"])
    return message["data"]


def heartbeat():
    seen = set()
    while not done.wait(60):
        try:
            report = call("session", "heartbeat", "--id", session)
            for alert in report.get("budgetWarnings", []):
                if alert["reason"] not in seen:
                    print(alert["message"], "Ursache offen.", file=sys.stderr)
                    seen.add(alert["reason"])
        except Exception:
            print("Kontakt zu DiskMoth prüfen.", file=sys.stderr)


timer = threading.Thread(target=heartbeat)
timer.start()
outcome = "failed"
try:
    batch = sys.stdin.buffer.read(1_048_577)
    if batch.strip():
        call("register", "--session", session, "--batch", batch=batch)
    outcome = "succeeded"
except KeyboardInterrupt:
    outcome = "cancelled"
    raise
finally:
    done.set()
    timer.join()
    print(json.dumps(call("session", "finish", "--id", session, "--outcome", outcome)))
