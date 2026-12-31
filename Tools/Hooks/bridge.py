"""Private lifecycle bridge for the locally installed DiskMoth 3.0 CLI."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import fcntl
import shlex
import tempfile
import stat
import sqlite3
import subprocess
import sys
import time
import uuid

HOME = Path(pwd.getpwuid(os.getuid()).pw_dir)
ARCHIVE = HOME / "Library/Application Support/DiskMoth"
BASE = ARCHIVE / "hooks-v3"
BINARY = HOME / "Applications/DiskMoth.app/Contents/MacOS/DiskMoth"
ENV = {"HOME": str(HOME), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"}
CLIENTS = ("codex", "claude")
EVENTS = ("PostToolUse", "PostToolUseFailure", "UserPromptSubmit", "PreToolUse", "Stop", "SessionEnd", "StopFailure", "Interrupt")
END = {"Stop": "succeeded", "Interrupt": "cancelled", "StopFailure": "failed", "SessionEnd": "cancelled"}
IDLE = 4 * 3600
BEAT = 60
MAX_ITEMS = 100
OUTPUTS = {"builds": "test-export", "game/.godot/imported": "import-cache",
           ".build": "package-cache", "node_modules": "package-cache", ".next": "package-cache"}


def private_dir(path):
    info = path.lstat()
    return (stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid()
            and info.st_mode & 0o077 == 0 and path.resolve() == path)


def project_parents():
    """Follow folder selections without granting the bridge access to linked or replaced trees."""
    yield HOME / "Documents/Code-Projekte", 1
    yield HOME / "Code-Projekte", 1
    yield HOME / ".codex/worktrees", 2
    yield HOME / "Worktrees", 2
    database = ARCHIVE / "agent/state.sqlite"
    try:
        if not private_dir(ARCHIVE) or not private_dir(database.parent):
            return
        info = database.lstat()
        if info.st_uid != os.getuid() or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            return
        db = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=0.1)
        try:
            db.execute("PRAGMA trusted_schema=OFF")
            saved = db.execute("SELECT path,inode,birth,single FROM project_folders LIMIT 65").fetchall()
        finally:
            db.close()
        if len(saved) > 64:
            return
        home_device = HOME.stat().st_dev
    except (OSError, sqlite3.Error):
        return
    for value, inode, birth, single in saved:
        if not isinstance(value, str) or not value.startswith("/") or len(value) >= 4096:
            continue
        parent = Path(value)
        if not parent.is_relative_to(HOME) or parent == HOME or ".." in parent.parts:
            continue
        parts = [part.lower() for part in parent.relative_to(HOME).parts]
        excluded = {"library","movies","music","pictures","applications","backups","backups.backupdb","node_modules"}
        if any(part.startswith(".") or part.endswith(".app") or part in excluded for part in parts):
            continue
        if len(parts) == 1 and parts[0] in ("documents","desktop","downloads"):
            continue
        try:
            if parent.resolve(strict=True) != parent:
                continue
            if single not in (0, 1):
                continue
            repo = parent / ".git"
            if repo.is_symlink() or bool(single) != (repo.is_dir() or repo.is_file()):
                continue
            if any(os.path.lexists(p / ".git") for p in parent.parents if p != HOME and p.is_relative_to(HOME)):
                continue
            info = parent.stat()
            if (stat.S_ISDIR(info.st_mode) and info.st_dev == home_device
                    and str(info.st_ino) == inode and int(info.st_birthtime) == birth):
                yield parent, 0 if single else 1
        except (OSError, RuntimeError, ValueError):
            continue


def workspace(value):
    """Match ProjectRoot without running project code or following a symlink."""
    if not isinstance(value, str) or not value or len(value) > 4096 or any(ord(c) < 32 for c in value):
        return None
    if value.startswith("~/"):
        value = str(HOME / value[2:])
    path = Path(value)
    if ".." in path.parts:
        return None
    for parent, count in project_parents():
        if not path.is_relative_to(parent):
            continue
        parts = path.relative_to(parent).parts
        if len(parts) < count:
            return None
        root = parent.joinpath(*parts[:count])
        git = root / ".git"
        try:
            if root.resolve(strict=True) == root and not git.is_symlink() and (git.is_file() or git.is_dir()):
                return root
        except (OSError, RuntimeError):
            pass
    return None


def locations(payload):
    cwd = payload.get("cwd")
    yield cwd
    if payload["hook_event_name"] not in ("PreToolUse","PostToolUse","PostToolUseFailure"):
        return
    tool = payload.get("tool_input")
    if not isinstance(tool, dict):
        return
    name = str(payload.get("tool_name", "")).lower()
    if name in ("read", "grep", "glob", "ls", "list", "search", "notebookread"):
        return
    for field in ("workdir", "cwd"):
        yield tool.get(field)
    if name in ("write", "edit", "multiedit", "notebookedit", "apply_patch"):
        for field in ("file_path", "path", "notebook_path"):
            yield tool.get(field)
    if name not in ("", "bash", "shell", "shell_command", "exec_command", "apply_patch",
                    "functions.exec", "functions.exec_command", "functions.apply_patch", "exec", "code_mode"):
        return
    # No evaluation, expansion, transcript access or free-text prompt matching.
    for field in ("command", "cmd", "code", "input"):
        data = tool.get(field)
        if not isinstance(data, str):
            continue
        data = data[:32768]
        for m in re.finditer(r"""(?:^|[;&\n]|\bcmd["']?\s*:\s*["'])\s*(?:cd\s+|git\s+-C\s+)(?:--\s+)?["']?([^\s;&|"'\x60$]+)""", data):
            yield m[1]
        for m in re.finditer(r"""\bworkdir["']?\s*:\s*["']([^"'\n]+)["']|^\*\*\* (?:Add|Update|Delete) File: (.+)$""", data, re.M):
            yield m[1] or m[2]


def snapshot(root):
    """Only direct outputs. An unreadable or excessive listing is not an empty baseline."""
    found = {}
    base = root.stat()
    for rel in (*OUTPUTS, "review"):
        p = root / rel
        try:
            s = p.lstat()
        except FileNotFoundError:
            continue
        if not stat.S_ISDIR(s.st_mode) or p.resolve() != p or s.st_dev != base.st_dev:
            raise ValueError()
        if rel != "review":
            found[rel] = OUTPUTS[rel]
            continue
        with os.scandir(p) as entries:
            for i, entry in enumerate(entries):
                if i >= 2000:
                    raise ValueError()
                if entry.is_dir(follow_symlinks=False) and not entry.name.startswith("."):
                    found["review/" + entry.name] = "review-evidence"
    return found


def execute(args, proof=None, batch=b""):
    cmd = [str(BINARY), "agent", *args, "--json"]
    if proof is not None:
        subprocess.run(cmd, input=proof + batch, capture_output=True, check=True,
                       timeout=85, env=ENV, cwd="/")
        return
    # Keep proof, JSON and diagnostics separate, even in concurrent threads.
    # A CLI retry uses a different owner secret, so never retry session start.
    reader, writer = os.pipe()
    try:
        try:
            result = subprocess.run(["/bin/bash", "-c", 'fd=$1; shift; exec "$@" 3>&"$fd"',
                                     "diskmoth", str(writer), *cmd], input=b"", pass_fds=(writer,),
                                    capture_output=True, check=True, timeout=85, env=ENV, cwd="/")
        finally:
            os.close(writer)
        os.set_blocking(reader, False)
        secret = os.read(reader, 66)
    finally:
        os.close(reader)
    if not re.fullmatch(b"[a-f0-9]{64}\n", secret):
        raise RuntimeError("proof")
    return json.loads(result.stdout)["data"]["sessionID"], secret


VERSION = "3.0"
RETRY = (1, 5, 30, 120, 600)
READ = {"read", "grep", "glob", "ls", "list", "search", "notebookread"}
LIMIT = 64000


def hashed(*parts):
    return hashlib.sha256(json.dumps(parts, separators=(",", ":")).encode()).hexdigest()


def encode(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode()


def atomic(path, value):
    descriptor, name = tempfile.mkstemp(dir=BASE, prefix=".tmp-")
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(encode(value))
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
    finally:
        Path(name).unlink(missing_ok=True)


def read(path, limit=LIMIT):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
        info = os.fstat(f.fileno())
        if not (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and
                info.st_mode & 0o777 == 0o600 and info.st_nlink == 1 and info.st_size <= limit):
            raise ValueError()
        return json.load(f)


def classify(payload, root):
    name = str(payload.get("tool_name", "")).lower()
    if name in READ:
        return "read", "unknown", set()
    tool = payload.get("tool_input") or {}
    if not isinstance(tool, dict):
        raise ValueError()
    command = tool.get("command", tool.get("cmd", ""))
    task, variant = "unknown", "unknown"
    targets = [tool.get(k) for k in ("file_path", "output", "output_path")]
    if isinstance(command, str) and len(command) < 32768 and not re.search(r"[;&|<>$\x60\n*()]", command):
        try:
            words = shlex.split(command)
        except ValueError:
            words = []
        if words:
            exe = Path(words[0]).name
            task = {"swift":"swift", "xcodebuild":"xcodebuild", "gradle":"gradle",
                    "gradlew":"gradle", "pytest":"test", "playwright":"playwright"}.get(exe, "unknown")
            if exe in ("godot","godot4","Godot") and any(w in words for w in ("--export-debug","--export-release")):
                task = "godot-export"
                targets.append(words[-1])
            if exe in ("npx","pnpm") and words[1:2] == ["playwright"]:
                task = "playwright"
            if task != "unknown":
                for i,w in enumerate(words[:-1]):
                    if w in ("--output","-o","--build-path","-derivedDataPath","-resultBundlePath","-archivePath"):
                        targets.append(words[i+1])
                for v in ("debug","release"):
                    if any(w.lower() in (v, "--export-"+v,"assemble"+v) for w in words):
                        variant = ("macos-" if "macos" in [w.lower() for w in words] else "") + v
    declared = set()
    for target in targets:
        if isinstance(target,str) and target:
            p = root / target
            if p.is_relative_to(root) and ".." not in p.parts:
                declared.add(str(p.relative_to(root)))
    return task, variant, declared


PRIVATE = set(("avi mov mp4 mkv m4v webm mpg mpeg mts m2ts 3gp flv wmv mxf vob ts wav mp3 ogg m4a aiff aif flac "
               "opus caf aac logicx band fcpxml fcpbundle photoslibrary psd dng cr3 arw heic pages numbers key docx "
               "xlsx pptx pem keychain sqlitebackup imovielibrary fcplibrary fcpbackup safetensors p12 pfx").split())


def safe_name(name):
    return (not name.startswith(".") and not any(ord(c)<32 for c in name)
            and name.lower() not in ("voices","stimmen","original media","secrets","credentials","backups")
            and name.lower().rsplit(".",1)[-1] not in PRIVATE)


def classify_step(payload, root):
    """Recognize only single, literal invocations. Never evaluate shell or JS."""
    task, variant, declared = classify(payload, root)
    tool = payload.get("tool_input") or {}
    name = str(payload.get("tool_name","")).lower()
    command = tool.get("command",tool.get("cmd"))
    code = tool.get("code",tool.get("input"))
    if name in ("functions.exec","exec","code_mode") and isinstance(code,str):
        match = re.fullmatch(r'\s*(?:text\(\s*)?await tools\.exec_command\((\{[^\n]*\})\)\s*\)?;?\s*',code)
        if match:
            try:
                spec = json.loads(match[1])
                if isinstance(spec,dict):
                    return classify_step(dict(payload,tool_name="exec_command",tool_input=spec),root)
            except ValueError:
                pass
    words = []
    if name in ("bash","exec_command","functions.exec_command","shell","shell_command") and isinstance(command,str):
        if not re.search(r"[;&|<>$\x60\n*()\\{}]",command) and len(command)<32768:
            try:
                words=shlex.split(command)
            except ValueError:
                words=[]
            if words:
                exe=words[0]
                if exe in ("pwd","ls","cat","head","tail","wc","du","df","stat","uname","whoami","readlink",
                           "/bin/ls","/bin/cat","/usr/bin/head","/usr/bin/tail"):
                    task="read"
                if exe=="rg" and not any(w.startswith(("--pre","--hostname-bin","--search-zip","-z")) for w in words):
                    task="read"
                # Plain inspection of source trees needs no output index.
                if (exe in ("find","/usr/bin/find") and len(words)>1
                        and not any(w.startswith("-") and w not in
                            ("-name","-type","-maxdepth","-mindepth","-print","-print0","-iname","-path","-size")
                            for w in words[1:])):
                    task="read"
                if exe=="swiftc" or (exe in ("xcrun","/usr/bin/xcrun") and words[1:2]==["swiftc"]):
                    task="swift"
                    if "-o" in words[:-1]:
                        declared.add(words[words.index("-o")+1])
    base = tool.get("workdir") or tool.get("cwd") or payload.get("cwd")
    targets=set()
    absolute = {v for v in [*words,tool.get("file_path"),tool.get("output"),tool.get("output_path")]
                if isinstance(v,str) and v.startswith("/")}
    for rel in declared:
        path = root / rel if str(root / rel) in absolute else Path(rel)
        if not path.is_absolute():
            if not isinstance(base,str) or not Path(base).is_absolute():
                continue
            path=Path(base)/path
        if not path.is_relative_to(root) or ".." in path.parts:
            continue
        parts=path.relative_to(root).parts
        if len(parts)>=2 and parts[0] in ("builds","review","test-results","build","tmp") and all(safe_name(p) for p in parts):
            targets.add("/".join(parts))
    return task,variant,targets


def index(root, declared, deadline, excluded=None, focused=False):
    objects, partial, remaining = [], False, 16384
    size = 0
    device = root.stat().st_dev
    stack = [root / p for p in reversed(("builds","review","test-results","build","tmp"))]
    # Package trees may contain millions of files. A stamp is a hint, never a byte delta.
    if focused:
        stack = []
    for rel in (() if focused else OUTPUTS):
        if rel == "builds":
            continue
        p = root / rel
        try:
            s = p.lstat()
            if stat.S_ISDIR(s.st_mode) and s.st_dev == device and p.resolve()==p:
                objects.append(dict(path=rel,object=hashed(s.st_dev,s.st_ino,s.st_birthtime)[:24],
                    generation=hashed(s.st_mtime_ns,s.st_ctime_ns)[:24],bytes=0,declared=False,stampOnly=True))
        except OSError:
            continue
    stack.extend(root / path for path in sorted(declared)
                 if all(safe_name(part) for part in Path(path).parts)
                 and Path(path).parts and Path(path).parts[0] in ("builds","review","test-results","build","tmp"))
    # Resolve each directory once. Stat children through its open descriptor,
    # never through a possibly substituted parent. Do not retain directory handles.
    seen = set()
    def observe(rel, st):
        nonlocal size, partial
        try:
            rel.encode("utf-8")
        except UnicodeError:
            partial = True
            return
        obj = dict(path=rel, object=hashed(st.st_dev,st.st_ino,st.st_birthtime)[:24],
                   generation=hashed(st.st_mtime_ns,st.st_ctime_ns,st.st_size,st.st_blocks)[:24],
                   bytes=st.st_blocks*512, declared=rel in declared)
        size += len(rel.encode("utf-8")) + 160
        if size <= 4194304:
            objects.append(obj)

    while stack:
        p = stack.pop()
        rel = str(p.relative_to(root))
        if rel in seen:
            continue
        seen.add(rel)
        if remaining <= 0 or time.monotonic() >= deadline:
            return objects, True
        remaining -= 1
        try:
            if focused and p.parent.resolve() != p.parent:
                partial = True
                continue
            st = p.lstat()
            if st.st_dev != device or st.st_uid != os.getuid() or stat.S_ISLNK(st.st_mode) or p.resolve() != p:
                partial = True
                continue
            if stat.S_ISREG(st.st_mode) and st.st_nlink == 1:
                observe(rel,st)
            elif focused and not stat.S_ISDIR(st.st_mode):
                partial = True
            elif stat.S_ISDIR(st.st_mode):
                fd = os.open(p,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
                try:
                    if not os.path.samestat(st,os.fstat(fd)):
                        return objects, True
                    with os.scandir(fd) as children:
                        for child in children:
                            if remaining <= 0 or time.monotonic() >= deadline:
                                return objects, True
                            if not safe_name(child.name):
                                continue
                            key = rel + "/" + child.name
                            if key in seen:
                                continue
                            try:
                                info = os.stat(child.name,dir_fd=fd,follow_symlinks=False)
                            except OSError:
                                partial = True
                                continue
                            if (child.name == "node_modules" and stat.S_ISDIR(info.st_mode)
                                    and info.st_dev == device and info.st_uid == os.getuid()):
                                # Package dependencies, like top-level node_modules, are hints only.
                                remaining -= 1
                                seen.add(key)
                                objects.append(dict(path=key,object=hashed(info.st_dev,info.st_ino,info.st_birthtime)[:24],
                                    generation=hashed(info.st_mtime_ns,info.st_ctime_ns)[:24],
                                    bytes=0,declared=False,stampOnly=True))
                                continue
                            if stat.S_ISDIR(info.st_mode):
                                if len(stack) >= remaining:
                                    return objects, True
                                stack.append(p/child.name)
                                continue
                            seen.add(key)
                            remaining -= 1
                            if stat.S_ISLNK(info.st_mode) and excluded is not None:
                                # Links are outside the regular-file sample. Never inspect targets.
                                excluded.append(1)
                            elif info.st_dev != device or info.st_uid != os.getuid() or stat.S_ISLNK(info.st_mode):
                                partial = True
                            elif stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
                                observe(key,info)
                                if size > 4194304:
                                    return objects, True
                    if st.st_ctime_ns != os.fstat(fd).st_ctime_ns or not os.path.samestat(st,p.lstat()):
                        partial = True
                except FileNotFoundError:
                    partial = True
                finally:
                    os.close(fd)
        except FileNotFoundError:
            continue
        except (OSError,RuntimeError):
            partial = True
    if size > 4194304:
        partial = True
    return objects, partial


# Receiver-only code. Parse one JSON object with bounded working memory. An
# ignored response may come *before* the event name or contain forged keys.
class QueueLimit(Exception):
    pass


class InputLimit(ValueError):
    pass


class HookInput:
    CHUNK = 65536
    MAX_BYTES = 128 * 1024 * 1024
    TOP = frozenset(("session_id", "agent_id", "turn_id", "hook_event_name", "cwd",
                     "tool_name", "tool_use_id", "tool_call_id", "call_id", "tool_input"))
    TOOL = frozenset(("workdir", "cwd", "file_path", "path", "notebook_path", "command",
                      "cmd", "code", "input", "output", "output_path"))
    # Each alternative consumes at least one character. No unbounded match spans chunks.
    TEXT = re.compile(r'(?:[^"\\\x00-\x1f]+|\\(?:["\\/bfnrt]|u[0-9A-Fa-f]{4}))*')
    SPACE = re.compile(r'[ \t\r\n]*')
    SCALAR = re.compile(r'null|true|false|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?')

    # Skip runs of simple elements in large, unselected output arrays. Keep the final
    # value for the ordinary parser, so a trailing comma is still invalid.
    SERIES = re.compile(r'(?:(?:' + SCALAR.pattern + r')[ \t\r\n]*,[ \t\r\n]*){1,512}')

    def __init__(self, stream):
        import codecs
        self.stream = stream
        self.decode = codecs.getincrementaldecoder("utf-8")().decode
        self.buf = ""
        self.pos = self.total = 0
        self.eof = self.partial = False
        self.deadline = time.monotonic() + 1.65

    def fill(self, count=1):
        while len(self.buf)-self.pos < count and not self.eof:
            if time.monotonic() > self.deadline:
                raise InputLimit()
            chunk = self.stream.read(self.CHUNK)
            self.total += len(chunk)
            if self.total > self.MAX_BYTES:
                raise InputLimit()
            self.eof = not chunk
            self.buf = self.buf[self.pos:] + self.decode(chunk, final=self.eof)
            self.pos = 0

    def peek(self):
        while True:
            self.fill()
            if self.pos == len(self.buf):
                return ""
            self.pos = self.SPACE.match(self.buf, self.pos).end()
            if self.pos < len(self.buf):
                return self.buf[self.pos]

    def take(self, char):
        if self.peek() != char:
            raise ValueError()
        self.pos += 1

    def string(self, limit):
        self.take('"')
        parts, size = [], 0
        while True:
            # At most six characters for a split \uXXXX escape.
            self.fill(6)
            start = self.pos
            self.pos = self.TEXT.match(self.buf, start).end()
            size += self.pos - start
            if limit and size <= limit:
                parts.append(self.buf[start:self.pos])
            if self.pos == len(self.buf):
                if self.eof:
                    raise ValueError()
                continue
            if self.buf[self.pos] == '"':
                self.pos += 1
                if not limit or size > limit:
                    return None
                return json.loads('"' + ''.join(parts) + '"')
            if self.buf[self.pos] != '\\' or self.eof or len(self.buf)-self.pos >= 6:
                raise ValueError()

    def value(self, depth, fields=None):
        if depth > 64:
            raise InputLimit()
        char = self.peek()
        if char in ("{", "["):
            self.pos += 1
            obj = {} if fields else None
            close = "}" if char == "{" else "]"
            if self.peek() != close:
                while True:
                    name = None
                    if char == "[" and not fields:
                        while True:
                            self.fill(4096)
                            run = self.SERIES.match(self.buf,self.pos)
                            if not run:
                                break
                            self.pos = run.end()
                            self.peek()
                    if char == "{":
                        name = self.string(256 if fields else 0)
                        self.take(":")
                    if fields and name in fields:
                        if name in obj:
                            raise ValueError()
                        if name == "tool_input" and self.peek() == "{":
                            obj[name] = self.value(depth+1, self.TOOL)
                        elif self.peek() == '"':
                            if name == "tool_input":
                                self.string(0)
                                self.partial = True
                                obj[name] = {}
                            else:
                                obj[name] = self.string(65536 if fields is self.TOOL else 16384)
                                if obj[name] is None:
                                    if fields is self.TOP:
                                        raise InputLimit()
                                    self.partial = True
                        else:
                            if fields is self.TOP:
                                self.fill(4)
                                if not self.buf.startswith("null",self.pos):
                                    raise ValueError()
                            elif self.peek() != "n":
                                self.partial = True
                            self.value(depth+1)
                            obj[name] = None
                    else:
                        self.value(depth+1)
                    if self.peek() != ",":
                        break
                    self.pos += 1
            self.take(close)
            return obj
        if char == '"':
            self.string(0)
            return
        self.fill(1025)
        match = self.SCALAR.match(self.buf,self.pos)
        if not match or match.end()-self.pos > 1024:
            raise ValueError()
        self.pos = match.end()

    def read(self):
        if self.peek() != "{":
            raise ValueError()
        event = self.value(0, self.TOP)
        if self.peek():
            raise ValueError()
        if self.partial:
            event["_partial"] = True
        return event



def receiver_workspace(value):
    # The long-lived worker keeps its proofs. Its original workspace() recognises
    # these same checkouts via the temporary identity supplied on receipt.
    direct = workspace(value)
    if direct is not None or not isinstance(value, str) or len(value) > 4096 or any(ord(c)<32 for c in value):
        return direct
    path = Path(HOME / value[2:] if value.startswith("~/") else value)
    base = HOME / "Worktrees"
    if not path.is_relative_to(base) or ".." in path.parts:
        return None
    current = base
    try:
        for i, part in enumerate(path.relative_to(base).parts[:8], 1):
            if part.startswith(".") or part.lower().endswith(".app") or part.lower() in (
                    "library","movies","music","pictures","applications","backups","backups.backupdb","node_modules"):
                return None
            current /= part
            if current.resolve(strict=True) != current or not current.is_dir():
                return None
            marker = current / ".git"
            try:
                mode = marker.lstat().st_mode
            except FileNotFoundError:
                continue
            if i >= 3 and (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
                return current
            return None
    except (OSError, RuntimeError, ValueError):
        return None
    return None


def wire_objects(objects, partial, *, extended=False):
    """Fit the existing worker. Never turn a truncated sample into a complete one."""
    if len(objects) <= 500 and len(encode(objects)) <= 55000:
        return objects, partial
    import base64
    import zlib
    def b64(data):
        return base64.b64encode(data).decode("ascii")
    # Keep both 96-bit identities. Repeated path prefixes and sizes compress
    # well, unlike interleaved high-entropy identifiers. No file contents.
    rows = sorted(objects, key=lambda x:x["path"])
    ids = b"".join(bytes.fromhex(x["object"]+x["generation"]) for x in rows)
    raw = encode(dict(paths=[x["path"] for x in rows], blocks=[x["bytes"]//512 for x in rows],
                      flags=[2 if x.get("stampOnly") else int(x["declared"]) for x in rows]))
    compressor = zlib.compressobj(6, zlib.DEFLATED, -15)
    packed = dict(version=1, count=len(rows), length=len(raw), ids=b64(ids),
                  fields=b64(compressor.compress(raw)+compressor.flush()),
                  checksum=b64(hashlib.sha256(ids+raw).digest()))
    if len(rows) <= 16384 and len(raw) <= 2097152 and len(encode(packed)) <= (1048576 if extended else 62500):
        return packed, partial
    # Highly variable names or an exceptional number of files may still
    # exceed the envelope. Retain the original priority order and mark the gap.
    prefix, size = [], 2
    for item in objects:
        size += len(encode(item))+1
        if size > 55000:
            break
        prefix.append(item)
    return prefix, True


def step_key(state, turn_key, tool, phase, now, signature):
    """Prefer a real key. An anonymous pair is timing evidence only, never output evidence."""
    explicit = hashed(turn_key, tool) if tool else None
    if not signature or state.get("ended") or state.get("ambiguous"):
        return explicit
    # Only salted digests live as long as this open turn. Neither names nor inputs persist.
    slot = hashed(turn_key, signature)
    pending = state.setdefault("pending", {})
    entry = pending.get(slot)
    if phase == "step_begin":
        if slot in pending:
            if not (entry and explicit and explicit == entry[0]):
                pending[slot] = None  # indistinguishable parallel calls: never guess
            return explicit
        if len(pending) >= 64:
            return explicit
        key = explicit or hashed(turn_key, uuid.uuid4().hex)
        pending[slot] = [key, now, bool(explicit)]
        return key
    if entry:
        if len(entry) == 4 and explicit != entry[0]:
            # Only the exact original Post can unblock a pre-prompt call.
            return explicit
        if explicit and entry[2] and explicit != entry[0]:
            pending[slot] = None
            return explicit
        del pending[slot]
        if 0 <= now-entry[1] < IDLE:
            return entry[0]
    return explicit


def receive(client, payload):
    if client not in CLIENTS or not isinstance(payload,dict):
        raise ValueError()
    event = payload["hook_event_name"]
    if event not in EVENTS:
        return
    phase = ("end" if event in END else "begin" if event == "UserPromptSubmit" else
             "step_begin" if event == "PreToolUse" else "step_end")
    started = time.monotonic()
    deadline = started + 1.1
    def identifier(name):
        value = payload.get(name)
        if value is not None and (not isinstance(value,str) or len(value) > 4096):
            raise ValueError()
        return value if value and value.strip() else None
    sid, turn = identifier("session_id"), identifier("turn_id")
    tool = identifier("tool_use_id") or identifier("tool_call_id") or identifier("call_id")
    signature = None
    if client == "claude" and sid and phase.startswith("step") and not payload.get("_partial"):
        name = identifier("tool_name")
        inputs = payload.get("tool_input")
        if name and isinstance(inputs,dict) and any(isinstance(inputs.get(k),str) and inputs[k]
                                                      for k in ("command","cmd","code","input","path","file_path","notebook_path")):
            signature = hashed(name, sorted(inputs.items()))
    now = int(time.time())
    current = list(dict.fromkeys(str(p) for x in locations(payload) if (p:=receiver_workspace(x))))[:6]
    samples = {}
    for i,name in enumerate(current):
        root = Path(name)
        try:
            task,variant,declared = classify_step(payload,root)
        except (ValueError,TypeError,OSError,RuntimeError):
            task,variant,declared = "unknown","unknown",set()
            payload = dict(payload,_partial=True)
        focused = bool(declared) and phase.startswith("step") and not payload.get("_partial") and task!="read"
        until = time.monotonic()+max(0,deadline-time.monotonic())/(len(current)-i)
        excluded = []
        objects,partial = [],False
        if phase.startswith("step") and task!="read":
            # Never lose the event because a checkout vanished during a probe.
            # Discard the first snapshot on retry. Combining two different
            # directory generations could manufacture a false creation.
            for attempt in range(2):
                excluded.clear()
                try:
                    objects,partial = index(root,declared,until,excluded,focused)
                except (OSError,ValueError,RuntimeError,UnicodeError):
                    objects,partial = [],True
                if (not partial or client!="claude" or attempt or len(objects)>4096
                        or time.monotonic()+.2 >= until):
                    break
        gap = "input" if payload.get("_partial") else "index" if partial else None
        objects,partial = wire_objects(objects,bool(gap),extended=True)
        samples[name] = task,variant,objects,partial,gap or ("transport" if partial else None),len(excluded),hashed("focus",*sorted(declared)) if focused else None
    # Allow a parallel burst of durable writes to drain. Keep the wait
    # inside the client timeout. The worker and fault writer keep their limit.
    with locked(min(1.15,max(.35,started+1.6-time.monotonic()))):
        enqueue(client,event,phase,sid,turn,tool,now,identifier("agent_id"),current,samples,signature)


@contextmanager
def locked(timeout=.35):
    fd = os.open(BASE,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try:
        until = time.monotonic()+timeout
        while True:
            try:
                fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic()>=until:
                    atomic(BASE/"overflow",int(time.time()))
                    raise
                time.sleep(.002)
        yield
    finally:
        os.close(fd)


def fault(code,client="unknown"):
    now = int(time.time())
    with locked():
        atomic(BASE/"overflow",now)
        file = BASE/"faults"
        try:
            data = read(file) if file.exists() else {}
            data = {k:v for k,v in data.items() if now-v["at"] < 30*86400}
        except (ValueError,OSError,TypeError,AttributeError,KeyError):
            data = {}
        client = client if client in CLIENTS else "unknown"
        key = "%d-%s-%s"%(now//86400,client,code)
        data[key] = dict(client=client,code=code,at=now,count=data.get(key,{}).get("count",0)+1)
        atomic(file,data)


def enqueue(client,event,phase,sid,turn,tool,now,agent,current,samples,signature=None):
    def snapshot_limit(required):
        # Samples live on disk, never load the queue into memory. Under
        # pressure preserve the original bound and the separate event reserve.
        base = 8 << 20
        if required <= base:
            return base
        try:
            fs = os.statvfs(BASE)
            free = fs.f_bavail * fs.f_frsize
        except OSError:
            return base
        return max(base,min(64 << 20,free // 128))

    marker = ARCHIVE / "agent.initialized"
    archive_id = marker.read_text() if marker.is_file() and not marker.is_symlink() else "new"
    salt = read(BASE/"salt") if (BASE/"salt").exists() else uuid.uuid4().hex
    if not (BASE/"salt").exists():
        atomic(BASE/"salt",salt)
    principal = hashed(salt,archive_id,client,sid,agent)
    path = BASE/"turns"
    turns = read(path,1048576) if path.exists() else {}
    turns = {k:v for k,v in turns.items() if now - v["at"] < 86400}
    group = hashed(principal,turn)
    previous = turns.get(group)
    # The resident worker forgets idle proofs. A late Post must not revive
    # authority, nor bind the next prompt to an owner that no longer exists.
    if previous and sid and (previous.get("idle") or now-previous["at"]>=IDLE):
        if phase in ("begin","step_begin"):
            previous = dict(id=uuid.uuid4().hex,roots=[],seq=0,ended=False,ambiguous=False)
        else:
            previous["idle"] = True
    if event == "SessionEnd":
        # A session notification is a fallback, never the beginning of a turn.
        # Codex normally omits turn_id here, even after an acknowledged Stop.
        if not turn:
            if not sid:
                return
            matches = [(k, v) for k, v in turns.items()
                       if not v.get("ended") and (k == group or v.get("principal") == principal)]
            if len(matches) != 1:
                return
            group, previous = matches[0]
            if previous.get("ambiguous") or not previous.get("roots"):
                return
        # A specific turn with a lost start still belongs in the delivery audit.
        if previous and (previous.get("ended") or not previous.get("roots")):
            return
    # A follow-up prompt in Claude need not have a turn_id or a preceding Stop.
    # Preserve the open owner and any in-flight tool IDs until a real boundary.
    followup = (client == "claude" and sid and previous and not previous.get("ended")
                and not previous.get("ambiguous") and previous.get("roots"))
    if not previous or (phase == "begin" and not turn and not followup):
        state = dict(id=hashed(group,turn or uuid.uuid4().hex),roots=[],seq=0,
                     ambiguous=bool(not sid or (client != "claude" and not turn and previous
                                                and not previous.get("ended"))))
    else:
        state = previous
    if phase == "begin" and state.get("pending"):
        # A late Post from the previous prompt can share the next tool's signature.
        # A known ID can clear its own slot. Anonymous or competing calls stay
        # blocked until Stop. A new Pre on a blocked slot cannot steal its Post.
        state["pending"] = {slot: entry[:3]+["followup"] if entry and entry[2] else None
                            for slot,entry in state["pending"].items()}
    state.update(at=now,seq=state["seq"]+1)
    if phase == "end":
        state["ended"] = True
        state.pop("principal", None)
        state.pop("pending", None)
        current = state["roots"] or current
    elif turn and not state.get("ended"):
        state["principal"] = principal
    state["roots"] = list(dict.fromkeys(state["roots"] + current))[:12]
    turns[group] = state
    files = list(BASE.glob("*.json"))
    envelopes = snapshots = 0
    # Under the enqueue lock. The resident worker removes the matching JSON
    # only after delivery. Retries keep the exact original snapshot.
    for part in BASE.glob("*.sample"):
        if not re.fullmatch(r"[0-9]{22}-[0-9a-f]{32}\.sample",part.name):
            continue
        try:
            info = part.lstat()
            try:
                part.with_suffix(".json").lstat()
            except FileNotFoundError:
                if (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
                        and info.st_nlink == 1 and info.st_mode & 0o777 == 0o600):
                    part.unlink()
                continue
            snapshots += info.st_size
        except FileNotFoundError:
            pass
    for p in files:
        try:
            envelopes += p.lstat().st_size
        except FileNotFoundError:
            pass
    outgoing = []
    for name in current:
        turn_key = hashed(state["id"],name)
        task,variant,objects,partial,gap,excluded,focus = samples.get(name,("unknown","unknown",[],False,None,0,None))
        tool_key = None
        ambiguous = bool(state["ambiguous"])
        if phase.startswith("step"):
            tool_key = step_key(state, turn_key, tool, phase, now, signature)
            if not tool_key:
                ambiguous = True
                tool_key = hashed(turn_key,uuid.uuid4().hex)
            if not tool or tool_key != hashed(turn_key, tool):
                partial, objects, gap = True, [], "identity"
        outcome = END.get(event,"failed" if event == "PostToolUseFailure" else
                          "unknown" if phase == "step_end" else "open")
        event_id = hashed(client,turn_key,tool_key,phase,event)
        data = dict(eventID=event_id, client=client, turnKey=turn_key, toolKey=tool_key, phase=phase,
                    root=name, task=task, variant=variant, outcome=outcome, hookVersion=VERSION,
                    seq=state["seq"], occurredAt=now, partial=partial, objects=objects,
                    ambiguous=ambiguous,receiver=56,gap=gap,excludedLinks=excluded)
        if focus:
            data["focus"] = focus
        size = len(encode(data))
        target = BASE / ("%022d-%s.json" % (time.time_ns(),uuid.uuid4().hex))
        snapshot = None
        # Reserve delivery capacity independently of optional file evidence.
        # Avoid dropping an entire multi-root turn when just one sample is large.
        if size > LIMIT and isinstance(objects,dict):
            blob = encode(objects)
            if snapshots + len(blob) <= snapshot_limit(snapshots + len(blob)):
                snapshot = objects
                snapshots += len(blob)
                data["objects"] = dict(sample=target.stem,sha256=hashlib.sha256(blob).hexdigest())
                size = len(encode(data))
        if size > LIMIT or envelopes + size > 6 * 1024 * 1024:
            if snapshot is not None:
                snapshots -= len(blob)
                snapshot = None
            if objects:
                data.update(objects=[],partial=True,gap="transport")
                size = len(encode(data))
        envelopes += size
        if size > LIMIT or envelopes > 8 * 1024 * 1024 or len(files)+len(outgoing) >= 4096:
            raise QueueLimit()
        outgoing.append((target,data,snapshot))
    if len(encode(turns)) > 1048576:
        raise QueueLimit()
    atomic(path,turns)
    for target,data,snapshot in outgoing:
        if snapshot is not None:
            atomic(target.with_suffix(".sample"),snapshot)
        atomic(target,data)


def receipt(e, action, proof=None, retry=None):
    msg = dict(grouped=True, event=e, action=action, proof=proof.decode().strip() if proof else None, retryAt=retry)
    return subprocess.run([str(BINARY),"hook-receive"],input=encode(msg),capture_output=True,timeout=10,
                          check=True,env=ENV,cwd="/").stdout.decode().strip()


class Worker:
    def __init__(self):
        self.live = {}
        self.retry = {}
        self.nextbeat = time.monotonic() + BEAT

    def deliver(self,e):
        key = e["turnKey"]
        owner = self.live.get(key)
        proof = owner["proof"] if owner else None
        state = receipt(e,"receive",proof)
        if state in ("acknowledged","ambiguous","failed","event_conflict"):
            return
        if time.time()-e["occurredAt"] >= 86400:
            receipt(e,"expired")
            return
        root = Path(e["root"])
        if state == "start":
            if receiver_workspace(str(root)) != root:
                receipt(e,"expired")
                return
            try:
                before = snapshot(root)
            except (ValueError,OSError):
                before = None
            peers = [v for v in self.live.values() if v["root"] == root]
            for peer in peers:
                peer["shared"] = True
            session,proof = execute(["session","start","--client",e["client"],"--root",str(root),
                                     "--task","coding","--request-id","h_"+key[:62]])
            owner = dict(session=session,proof=proof,before=before,shared=bool(peers),root=root)
            self.live[key] = owner
        owner["touch"] = time.time()
        if state != "recorded":
            if receipt(e,"attach",proof) != "recorded":
                return
        if e["phase"] == "end":
            if e["outcome"] == "succeeded" and owner["before"] is not None and not owner["shared"]:
                after = snapshot(root)
                batch = []
                for rel in sorted(after.keys()-owner["before"].keys()):
                    p = root / rel
                    if p.resolve() != p or not p.is_dir() or p.stat().st_dev != root.stat().st_dev:
                        continue
                    if not owner.get("start",owner["touch"]) <= p.stat().st_birthtime <= e["occurredAt"]+1:
                        continue
                    batch.append(dict(path=str(p),kind=after[rel],purpose="coding",
                                      retain="until-review" if after[rel]=="review-evidence" else "until-finish"))
                if 0 < len(batch) <= MAX_ITEMS:
                    execute(["register","--session",owner["session"],"--batch"],proof,encode(batch))
            execute(["session","finish","--id",owner["session"],"--outcome",e["outcome"]],proof)
            self.live.pop(key,None)
        else:
            owner.setdefault("start",owner["touch"])
        receipt(e,"ack",proof)

    def drain(self):
        blocked = set()
        if time.monotonic() >= self.nextbeat:
            self.nextbeat = time.monotonic()+BEAT
            for k,v in list(self.live.items()):
                if time.time()-v["touch"] > IDLE:
                    self.live.pop(k)
                    continue
                try:
                    execute(["session","heartbeat","--id",v["session"]],v["proof"])
                except (OSError,subprocess.SubprocessError):
                    pass
        for p in sorted(BASE.glob("*.json")):
            try:
                e = read(p)
                if (not isinstance(e,dict) or not isinstance(e.get("turnKey"),str)
                        or not isinstance(e.get("occurredAt"),int) or not isinstance(e.get("eventID"),str)):
                    raise ValueError()
            except (OSError,ValueError,TypeError):
                fault("invalid_event")
                if not p.is_dir():
                    p.unlink(missing_ok=True)
                continue
            if e.get("hookVersion")!=VERSION or time.time()-e["occurredAt"] >= 86400:
                expired = e.get("hookVersion")==VERSION
                if expired:
                    try:
                        receipt(e,"expired")
                    except (OSError,subprocess.SubprocessError):
                        pass
                fault("expired" if expired else "version_mismatch",e.get("client"))
                p.unlink(missing_ok=True)
                self.retry.pop(p,None)
                continue
            key = e["turnKey"]
            attempts,due = self.retry.get(p,(0,0))
            if key in blocked or time.time()<due:
                blocked.add(key)
                continue
            try:
                self.deliver(e)
                p.unlink()
                self.retry.pop(p,None)
            except (OSError,ValueError,RuntimeError,subprocess.SubprocessError,KeyError,TypeError) as err:
                if isinstance(err,(KeyError,TypeError,ValueError)) or getattr(err,"returncode",None)==2:
                    fault("invalid_event",e.get("client"))
                    p.unlink(missing_ok=True)
                    self.retry.pop(p,None)
                    continue
                blocked.add(key)
                due = int(time.time())+RETRY[min(attempts,len(RETRY)-1)]
                self.retry[p]=(attempts+1,due)
                try:
                    receipt(e,"retry_wait",retry=due)
                except (OSError,subprocess.SubprocessError):
                    pass


def main():
    os.umask(0o077)
    if not private_dir(ARCHIVE):
        return
    BASE.mkdir(mode=0o700,exist_ok=True)
    if not private_dir(BASE):
        return
    client = sys.argv[1]
    if client == "serve":
        with (BASE/"worker").open("a") as f:
            fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
            worker = Worker()
            while True:
                worker.drain()
                time.sleep(.25 if worker.live else 1)
    else:
        try:
            payload = HookInput(sys.stdin.buffer).read()
        except InputLimit:
            fault("oversize",client)
            return
        try:
            receive(client,payload)
        except QueueLimit:
            fault("queue_full",client)
        except BlockingIOError:
            fault("queue_busy",client)
        except OSError:
            fault("queue_io",client)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        # Never pass a payload, failure or model context back to the client.
        try:
            if private_dir(BASE) and sys.argv[1] in CLIENTS:
                fault("input_invalid",sys.argv[1])
        except Exception:
            pass
