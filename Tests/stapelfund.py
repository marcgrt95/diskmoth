"""Finds the invented stacks with the real binary and checks every single path.

Usage: stapelfund.py <binary> [<older binary>]
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
sys.path.insert(0,str(Path(__file__).parent))
import stapelwelt

os.umask(0o077)

def lzfse(path):
    """The stored check names every unit. The answer for agents only shows the first ones."""
    code = "import Foundation\nlet d = try! Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))\nFileHandle.standardOutput.write(try! (d as NSData).decompressed(using:.lzfse) as Data)"
    helper = Path(path).parent/"lesen.swift"; helper.write_text(code)
    return json.loads(subprocess.run(["/usr/bin/xcrun","swift",helper,path],check=True,capture_output=True).stdout)

def main():
    binary, old = sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else None
    with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-stapelfund.") as tmp:
        tmp = Path(tmp).resolve(); root = tmp/"root"; root.mkdir()
        # The clock of the test runs six days ahead. So all rest periods apply unchanged.
        t = time.time(); cases = stapelwelt.build(root,tmp,t)
        print(f"Welt in {time.time()-t:.1f} s")
        def run(b,name,*args):
            env = dict(os.environ,DISKMOTH_HOME=str(tmp/name),DISKMOTH_WURZEL=str(root),DISKMOTH_TAGE="6",DISKMOTH_RUHE="0" if b == old else "900",GIT_CONFIG_GLOBAL="/dev/null")
            return subprocess.run([b,*args],env=env,check=True,capture_output=True,text=True).stdout
        # git renews the date of its own index when somebody asks for the state of a repository.
        def reads(): return {str(p):p.lstat().st_atime_ns for p in root.rglob("*") if p.is_file() and not p.is_symlink() and ".git" not in p.parts}
        before = reads()
        t = time.time(); run(binary,"neu","erfassen"); took = time.time()-t
        index, checks = lzfse(tmp/"neu/stapel.lzfse"), lzfse(tmp/"neu/stapelpruefung.lzfse")
        stacks = {s["id"]:s for s in index["stacks"]}
        by = {c["stackID"]:c for c in checks["items"] if c["keep"] == 3}
        after = reads(); bad = [f"Zugriffsdatum geändert: {p[len(str(root)):]}" for p in before if after.get(p) != before[p]]
        print(f"{len(before)} Dateien geprüft, {len(bad)} Zugriffsdaten geändert")
        found = 0; wanted = sum(1 for c in cases.values() if c["place"])
        offered = {u["path"]:u["proof"] for c in by.values() for u in c["units"]}
        for name,case in cases.items():
            if case["place"] is None:
                for s in stacks.values():
                    if s["sign"] != "product" and (s["place"]+"/").startswith(str(case["under"])+"/"): bad.append(f"{name}: falscher Fund {s['title']}")
            else:
                hit = [s for s in stacks.values() if (s["sign"] == "product" if case["place"] == "product" else s["place"] == str(case["place"]))]
                if hit: found += 1
                else: bad.append(f"{name}: nicht gefunden")
            go = {str(p) for p in case["go"]}; stay = {str(p) for p in case["stay"]}
            for p in sorted(go-set(offered)): bad.append(f"{name}: fehlt im Paket {p[len(str(root)):]}")
            for u in offered:
                if any(u == p or u.startswith(p+"/") or p.startswith(u+"/") for p in stay): bad.append(f"{name}: FALSCH VORGESCHLAGEN {u[len(str(root)):]}")
            print(f"{'ok  ' if not any(b.startswith(name+':') for b in bad) else 'NEIN'} {name}: {len(go & set(offered))} von {len(go)} können gehen, {len(stay)} müssen bleiben")
        extra = set(offered)-{str(p) for c in cases.values() for p in c["go"]}
        for u in sorted(extra): bad.append(f"Ohne Auftrag vorgeschlagen: {u[len(str(root)):]} ({offered[u]})")
        gain = sum(c["gain"] for c in by.values())
        answer = run(binary,"neu","agent","stacks","--json")
        print(f"{found} von {wanted} Stapeln, {len(offered)} Einheiten, {gain/1e9:.2f} GB, Scan mit Prüfung {took:.1f} s, erste Antwort {len(answer)} Byte")
        for s in stacks.values(): print("   ",s["title"],"|",s["count"],"|",by.get(s["id"],{}).get("held") and [(h["reason"],h["count"]) for h in by[s["id"]]["held"]])
        if old:
            t = time.time(); run(old,"alt","erfassen")
            data = json.loads(run(old,"alt","agent","status","--json"))["data"]
            print("Vorher:",json.dumps({k:data.get(k) for k in ("merge","cleanup","candidates") if data.get(k) is not None})[:600])
        for b in bad: print("  -",b)
        return 1 if bad else 0

if __name__ == "__main__": sys.exit(main())
