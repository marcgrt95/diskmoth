"""Measure fresh CLI processes and repeated protocol reads against the same fake store."""
import json
import os
from pathlib import Path
import statistics
import sqlite3
import subprocess
import sys
import time
from mcp_client import Client

binary, n = sys.argv[1:3]
home = Path(os.environ["DISKMOTH_HOME"])
assert home.parent.name.startswith("diskmoth-agent.") and n in ("58","1000")
tree = Path(os.environ["DISKMOTH_WURZEL"]) / "Documents/Code-Projekte/budget"
if not tree.exists():
    subprocess.run(["git","init","-q",tree],check=True)
    subprocess.run(["git","-C",tree,"-c","user.name=Test","-c","user.email=t@example.invalid","commit","-qm","fixture","--allow-empty"],check=True)
def cli(op,args):
    cmd=[binary,"agent",op,"--json"]
    for k,v in args.items():
        cmd.extend(["--"+k,str(v)])
    return json.loads(subprocess.check_output(cmd,timeout=10))["data"]

session = json.loads(subprocess.check_output([binary,"messen","--client","codex","--task","bench","--pfad",str(tree),
                      "--json","--","/usr/bin/true"],cwd=tree,timeout=60))["data"]["sessionID"]
client=Client("2025-11-25")
try:
    ops=[("summary",dict(session=session))]
    if "health" in cli("capabilities",{})["operations"]:
        ops += [("health",dict(days=7)),("incidents",{"from":1,"to":1800015820})]
    if "resolve" in cli("capabilities",{})["operations"]:
        initial=client.tool("resolve",{"gainGB":1,"requestID":"budget"+n})
        ops += [("resolution",dict(id=initial["resolutionID"])),("areas",{"limit":5}),("reviews",{}),("resolutions",{})]
        with sqlite3.connect("file:"+str(home/"agent/state.sqlite")+"?mode=ro",uri=True) as db:
            action=db.execute("SELECT actionID FROM plans WHERE state='partial' ORDER BY createdAt DESC LIMIT 1").fetchone()
        assert action
        ops.append(("receipt",{"id":action[0]}))
    if "providers" in cli("capabilities",{})["operations"]:
        ops += [("providers",{}),("clones",{}),("preflight",{})]
    for name,args in ops:
        for mode,call in (("CLI",cli),("MCP",client.tool)):
            samples=[]
            for _ in range(30):
                start=time.monotonic_ns()
                data=call(name,args)
                samples.append((time.monotonic_ns()-start)/1000000)
            size=len(json.dumps(data,ensure_ascii=False,separators=(",",":")).encode())
            assert size<4096,(name,size)
            print(n,name,mode,"n=30 p50=%.1f p95=%.1f ms %d B"%(statistics.median(samples),sorted(samples)[28],size),flush=True)
finally:
    client.close()
