"""Preview by default. Change only DiskMoth entries, keeping unrelated matchers and hooks."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import stat
import subprocess
import tempfile

HOME = Path.home()
BASE = HOME / ".local/share/diskmoth-hooks"
SOURCE = Path(__file__).with_name("bridge.py").read_bytes()
# Build 41 worker. Keep its process, original snapshot and in-memory proofs alive.
WORKER_SHA = "34840e463c48794374d572fc36d89436fc678a45f0479cc436e785251eed8fa3"
DIGEST = hashlib.sha256(SOURCE).hexdigest()[:20]
TARGET = BASE / ("bridge-" + DIGEST + ".py")
LABEL = "io.github.marcgrt95.diskmoth.tasks3"
PLIST = HOME / "Library/LaunchAgents" / (LABEL+".plist")
FILES = {"codex":HOME/".codex/hooks.json","claude":HOME/".claude/settings.json"}
EVENTS = ["UserPromptSubmit","PreToolUse","PostToolUse","Stop","SessionEnd"]
EXTRA = {"codex":["Interrupt"],"claude":["PostToolUseFailure","StopFailure"]}


def command(client):
    return ["/usr/bin/python3","-I","-S",str(TARGET),client]


def write(p, data, expected=None):
    if p.is_symlink() or p.parent.resolve() != p.parent:
        raise ValueError("Unsicherer Zielpfad")
    fd, tmp = tempfile.mkstemp(dir=p.parent)
    try:
        with os.fdopen(fd,"wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        if (p.read_bytes() if p.exists() else None) != expected:
            raise ValueError("Datei hat sich geändert. Vorschau erneut starten.")
        os.replace(tmp,p)
    finally:
        Path(tmp).unlink(missing_ok=True)


def owned(h,client):
    if h.get("type") != "command":
        return False
    try:
        words = shlex.split(h.get("command",""))
    except ValueError:
        return False
    return (len(words)==5 and words[:3]==command(client)[:3] and words[-1]==client
            and Path(words[3]).parent==BASE and re.fullmatch(r"bridge-[a-f0-9]{20}\.py",Path(words[3]).name))


def plan(data,client,restore=None):
    hooks = data.setdefault("hooks",{})
    old = {}
    for name in list(hooks):
        groups = hooks[name]
        for group in list(groups):
            items = group["hooks"]
            for item in list(items):
                if owned(item,client):
                    if name in old or set(group) != {"hooks"}:
                        raise ValueError("Abweichende Matcher oder doppelte Einträge")
                    if restore is not None and shlex.split(item["command"]) != command(client):
                        raise ValueError("Inzwischen wurde eine andere Version installiert.")
                    items.remove(item)
                    old[name] = item
                    if not items:
                        groups.remove(group)
        if not groups:
            del hooks[name]
    updates = restore if restore is not None else {
        k:dict(type="command",command=shlex.join(command(client)),timeout=3) for k in EVENTS+EXTRA[client]}
    for name,item in updates.items():
        hooks.setdefault(name,[]).append(dict(hooks=[item]))
    return old


def client_version(name):
    candidates = ([Path("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"),
                   Path("/Applications/Codex.app/Contents/Resources/codex")] if name == "codex" else
                  [HOME/".local/bin/claude",Path("/opt/homebrew/bin/claude")])
    for binary in candidates:
        if not binary.is_file():
            continue
        try:
            output = subprocess.run([str(binary),"--version"],capture_output=True,timeout=5,check=True,text=True)
            match = re.search(r"(\d+)\.(\d+)\.(\d+)",output.stdout)
            if match:
                return tuple(map(int,match.groups()))
        except (OSError,subprocess.SubprocessError):
            continue
    return (0,0,0)


def checked_bridge(path, sha):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077
            or info.st_nlink != 1 or path.resolve() != path or hashlib.sha256(path.read_bytes()).hexdigest() != sha):
        raise ValueError("Abweichende Brücke")


def update_receivers(original, undo):
    # The only compatible change lives in enqueue(). Never unload a launch agent.
    worker = BASE / ("bridge-" + WORKER_SHA[:20] + ".py")
    checked_bridge(worker, WORKER_SHA)
    args = command("serve")
    args[3] = str(worker)
    expected = dict(Label=LABEL,ProgramArguments=args,KeepAlive=True,RunAtLoad=True,ThrottleInterval=10)
    if PLIST.resolve() != PLIST or plistlib.loads(PLIST.read_bytes()) != expected:
        raise ValueError("Worker wurde geändert.")
    def worker_code(blob):
        prefix, body = blob.split(b"\ndef enqueue(",1)
        return prefix, body.split(b"\ndef receipt(",1)[1]
    if worker_code(worker.read_bytes()) != worker_code(SOURCE):
        raise ValueError("Worker wurde geändert.")
    current, destination = (TARGET, worker) if undo else (worker, TARGET)
    revisions = {}
    for client, raw in original.items():
        doc = json.loads(raw)
        seen = set()
        for name, groups in doc["hooks"].items():
            for group in groups:
                for hook in group["hooks"]:
                    if not owned(hook, client):
                        continue
                    if (name in seen or set(group) != {"hooks"} or len(group["hooks"]) != 1
                            or shlex.split(hook["command"])[3] != str(current)):
                        raise ValueError("Abweichende Matcher oder doppelte Einträge")
                    seen.add(name)
                    hook["command"] = shlex.join([*command(client)[:3],str(destination),client])
        if seen != set(EVENTS+EXTRA[client]):
            raise ValueError("Inzwischen wurde eine andere Version installiert.")
        revisions[client] = (json.dumps(doc,ensure_ascii=False,indent=2)+"\n").encode()
    if not undo and not TARGET.exists():
        write(TARGET,SOURCE)
    checked_bridge(TARGET, hashlib.sha256(SOURCE).hexdigest())
    return revisions


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode",choices=["preview","apply","rollback","update","undo-update"],default="preview",nargs="?")
    parser.add_argument("--confirm")
    args = parser.parse_args()
    os.umask(0o077)
    snapshot = BASE/("restore-"+DIGEST+".json")
    if args.mode == "rollback" and not snapshot.exists():
        raise SystemExit("App-Version oder Sicherung prüfen.")
    restore = json.loads(snapshot.read_bytes()) if args.mode=="rollback" else None
    original = {client:p.read_bytes() for client,p in FILES.items()}
    revisions = {}
    before = {}
    supported = True
    for client,raw in original.items():
        obj = json.loads(raw)
        version = client_version(client)
        minimum = {"codex":(0,179,0),"claude":(2,1,310)}[client]
        agrees = minimum <= version and minimum[0]==version[0]
        print(client,".".join(map(str,version)),"geprüfte Version" if agrees else "unbekannte Version")
        supported = supported and agrees
        before[client] = plan(obj,client,restore[client] if restore is not None else None)
        revisions[client] = (json.dumps(obj,ensure_ascii=False,indent=2)+"\n").encode()
        print(client, "vorher",len(before[client]),"danach",len(restore[client]) if restore else len(EVENTS+EXTRA[client]))
    print("Hook 3.0",DIGEST)
    if args.mode=="preview":
        return
    if args.confirm!=DIGEST or BASE.resolve()!=BASE or BASE.stat().st_uid!=os.getuid() or BASE.stat().st_mode & 0o077:
        raise SystemExit("Vorschau oder privates Hook-Verzeichnis fehlt.")
    job = plistlib.dumps(dict(Label=LABEL,ProgramArguments=command("serve"),KeepAlive=True,RunAtLoad=True,ThrottleInterval=10))
    domain = "gui/%d"%os.getuid()
    updating = args.mode in ("update","undo-update")
    if args.mode == "undo-update":
        # A newer or missing client/app must not strand the previous receiver.
        revisions = update_receivers(original, undo=True)
    elif restore is None:
        if not supported:
            raise SystemExit("Unbekannte Clientversion. Bestehende Hooks bleiben erhalten.")
        binary = HOME/"Applications/DiskMoth.app/Contents/MacOS/DiskMoth"
        info = plistlib.loads((binary.parents[1]/"Info.plist").read_bytes())
        if (info.get("CFBundleIdentifier") != "io.github.marcgrt95.diskmoth" or snapshot.exists()
                or info.get("CFBundleShortVersionString") not in ("3.0","3.1","3.2","3.3","4.0","4.1","4.2","5.0")):
            raise SystemExit("App-Version oder Sicherung prüfen.")
        if updating:
            revisions = update_receivers(original, undo=False)
        else:
            if PLIST.exists() or PLIST.is_symlink() or TARGET.is_symlink():
                raise SystemExit("Bestehenden Worker und bisherige Version prüfen.")
            if not TARGET.exists():
                write(TARGET,SOURCE)
            if TARGET.read_bytes()!=SOURCE:
                raise ValueError("Abweichende Brücke")
            write(snapshot,json.dumps(before).encode())
            try:
                write(PLIST,job)
                subprocess.run(["launchctl","bootstrap",domain,str(PLIST)],check=True)
            except Exception:
                if PLIST.exists() and PLIST.read_bytes()==job:
                    PLIST.unlink()
                snapshot.unlink()
                raise
    elif PLIST.read_bytes()!=job or TARGET.read_bytes()!=SOURCE:
        raise ValueError("Worker wurde geändert.")
    if restore is not None:
        queue = HOME / "Library/Application Support/DiskMoth/hooks-v3"
        if any(queue.glob("*.json")):
            raise SystemExit("Zustellung noch offen. Erst nach dem Abschluss zurücknehmen.")
    done = []
    try:
        for client,p in FILES.items():
            write(p,revisions[client],original[client])
            done.append(client)
    except Exception:
        for client in done:
            write(FILES[client],original[client],revisions[client])
        if restore is None and not updating:
            subprocess.run(["launchctl","bootout",domain,str(PLIST)],check=True)
            PLIST.unlink()
            snapshot.unlink()
        raise
    if restore:
        subprocess.run(["launchctl","bootout",domain,str(PLIST)],check=True)
        PLIST.unlink()
        snapshot.unlink()
    print("Codex-Hooks über den Vertrauensdialog prüfen.")


if __name__=="__main__":
    main()
