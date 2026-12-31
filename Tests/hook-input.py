"""Receiver regressions. Real system Python, isolated queue, no installed clients or archive."""
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("bridge", Path(__file__).resolve().parents[1]/"Tools/Hooks/bridge.py")
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)


class Input(unittest.TestCase):
    def parse(self, raw):
        return b.HookInput(io.BytesIO(raw)).read()

    def test_chunks(self):
        # Split an escape, a multibyte character, a number, a field name and a null.
        minimal = dict(tool_name='a\\"∑\n🚀',agent_id=None,session_id="s",turn_id="t",hook_event_name="PreToolUse",
                       tool_input=dict(command="echo x",workdir="ä"))
        for ascii_only in (True,False):
            raw = json.dumps(dict(noise=[True,False,None,1.42e-9,{},["b"]],**minimal),ensure_ascii=ascii_only).encode()
            for chunk in range(1,37):
                reader = b.HookInput(io.BytesIO(raw))
                reader.CHUNK = chunk
                self.assertEqual(reader.read(),minimal)

    def test_bounded(self):
        for raw in (b'{}{}',b'{"x":tr',b'{"a":1,}',b'{"x":"\\u01"}',b'{"x":[1,]}',b'{"x":"\\q"}',
                    b'{"a":01}',b'{"x":"\xff"}',b'{"x":' + b'['*66+b']'*66+b'}',
                    b'{"cwd":"a","\\u0063wd":"b"}',b'{"tool_input":{"cmd":1,"cmd":"other"}}'):
            with self.assertRaises(ValueError):
                self.parse(raw)
        reader = b.HookInput(io.BytesIO(b'{"prompt":"large"}'))
        reader.MAX_BYTES = 12
        with self.assertRaises(b.InputLimit):
            reader.read()
        reader = b.HookInput(io.BytesIO(b'{}'))
        reader.deadline = 0
        with self.assertRaises(b.InputLimit):
            reader.read()
        data = self.parse(json.dumps(dict(tool_input=dict(command="x"*80000,workdir="/tmp"))).encode())
        self.assertTrue(data["_partial"])
        self.assertIsNone(data["tool_input"]["command"])
        self.assertEqual(data["tool_input"]["workdir"],"/tmp")

    def test_structured(self):
        raw = b'{"tool_response":['+b'0,'*650000+b'false],"call_id":"T"}'
        self.assertEqual(self.parse(raw),{"call_id":"T"})
        with self.assertRaises(ValueError):
            self.parse(raw.replace(b'false]',b']'))
        obj = self.parse(b'{"tool_input":{"command":["ls","-l"]}}')
        self.assertTrue(obj["_partial"])
        self.assertNotIn("_partial",self.parse(b'{"tool_input":{"command":null}}'))

    def test_irrelevant_fields(self):
        for n in (1048575,1048576,1048577,8*1024*1024):
            tail = b',"session_id":"real","hook_event_name":"Stop"}'
            body = b'{"tool_response":{"session_id":"forged","body":"'
            raw = body + b'x'*(n-len(body)-len(tail)-2) + b'"}' + tail
            self.assertEqual(len(raw),n)
            self.assertEqual(self.parse(raw),{"session_id":"real","hook_event_name":"Stop"})
            with self.assertRaises(ValueError):
                self.parse(raw[:-1])


class Receiver(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir="/private/tmp")
        self.addCleanup(self.temp.cleanup)
        b.HOME = Path(self.temp.name)
        b.ARCHIVE = b.HOME/"archive"
        b.BASE = b.ARCHIVE/"hooks-v3"
        b.BASE.mkdir(parents=True,mode=0o700)
        self.root = b.HOME/"Documents/Code-Projekte/demo"
        (self.root/".git").mkdir(parents=True)
        self.client = "claude"

    def send(self,event,**extra):
        obj = dict(hook_event_name=event,session_id="secret-session",cwd=str(self.root),
                   tool_name="Bash",tool_input={"command":"echo secret-command"})
        obj.update(extra)
        b.receive(self.client,b.HookInput(io.BytesIO(json.dumps(obj).encode())).read())
        rows = []
        for f in sorted(b.BASE.glob("*.json")):
            rows.append(json.loads(f.read_bytes()))
            f.unlink()
        for f in b.BASE.iterdir():
            self.assertNotIn(b"secret-",f.read_bytes())
        self.assertNotIn("secret-",json.dumps(rows))
        self.assertFalse((b.BASE/"overflow").exists())
        self.assertEqual(len(rows),1)
        return rows[0]

    def test_parallel_start(self):
        import threading
        fd = os.open(b.BASE,os.O_RDONLY)
        b.fcntl.flock(fd,b.fcntl.LOCK_EX)
        unlock = threading.Timer(.43,os.close,args=(fd,))
        unlock.start()
        try:
            row=self.send("PreToolUse",tool_use_id="parallel",tool_name="Read")
            self.assertEqual((row["phase"],row["task"],row["partial"]),("step_begin","read",False))
        finally:
            unlock.join()

    def test_transient_directory(self):
        from unittest.mock import patch
        with patch.object(b,"index",side_effect=[([{"bad":True}],True),([],False)]) as probe:
            row=self.send("PreToolUse",tool_use_id="retry")
            self.assertEqual(probe.call_count,2)
            self.assertFalse(row["partial"])
            self.assertEqual(row["objects"],[])
        with patch.object(b,"index",side_effect=FileNotFoundError()):
            row=self.send("PreToolUse",tool_use_id="lost")
            self.assertEqual((row["phase"],row["partial"],row["gap"]),("step_begin",True,"index"))

    def test_find_command(self):
        for cmd,read in [("find review -type f -print",True),("find review -delete",False),
                         ("find review -exec touch tmp/out",False),("find review > tmp/log",False)]:
            row=self.send("PreToolUse",tool_use_id=cmd,tool_input={"command":cmd})
            self.assertEqual(row["task"]=="read",read)

    def test_idle_ownership(self):
        for client, event, turn in (("codex","PreToolUse","a"),("claude","UserPromptSubmit",""),("claude","PreToolUse","b")):
            self.client=client
            start=self.send("UserPromptSubmit",turn_id=turn)
            records=b.read(b.BASE/"turns")
            for row in records.values():
                row["at"]-=b.IDLE+1
            b.atomic(b.BASE/"turns",records)
            fresh=self.send(event,turn_id=turn,tool_use_id="new")
            self.assertNotEqual(fresh["turnKey"],start["turnKey"],(client,event))
            self.assertEqual(fresh["seq"],1)
            self.assertFalse(fresh["ambiguous"])

    def test_targeted_and_read(self):
        (self.root/"review").mkdir()
        (self.root/"review"/"noise").touch()
        for client in b.CLIENTS:
            self.client=client
            self.send("UserPromptSubmit",turn_id="focus")
            def row(phase, cmd, key):
                return self.send(phase,turn_id="focus",tool_use_id=key,tool_input={"command":cmd})
            for cmd in ("cat review/noise","rg needle","ls","pwd"):
                result=row("PreToolUse",cmd,cmd)
                self.assertEqual((result["task"],result["objects"]),("read",[]))
            for cmd in ("cat x > review/y","cat x && touch review/y","rg --pre foo bar"):
                self.assertNotEqual(row("PreToolUse",cmd,cmd)["task"],"read")
            dest=self.root/"builds"/client
            dest.parent.mkdir(exist_ok=True)
            cmd="swiftc a.swift -o builds/"+client
            before=row("PreToolUse",cmd,"create")
            dest.write_text("test")
            after=row("PostToolUse",cmd,"create")
            self.assertEqual(before["focus"],after["focus"])
            self.assertEqual(before["objects"],[])
            self.assertEqual([o["path"] for o in after["objects"]],["builds/"+client])
            self.assertTrue(after["objects"][0]["declared"])
            self.assertNotIn("focus",row("PreToolUse","swiftc a -o review/../foo","escape"))
            self.assertNotIn("focus",row("PreToolUse","swiftc a -o review/private.mov","media"))

    def test_pressure_keeps_both_clients(self):
        from unittest.mock import patch
        with patch.object(b.os,"statvfs",side_effect=OSError()):
            self.check_small_volume()

    def check_small_volume(self):
        # Reproduce an 8 MiB burst without touching any real archive.
        for n in range(8):
            f=b.BASE/("%022d-%032x.json"%(n,n))
            b.atomic(f,{})
            with f.with_suffix(".sample").open("wb") as s:
                s.truncate(1048576)
        sample=dict(version=1,fields="a"*100000)
        for client in b.CLIENTS:
            b.enqueue(client,"PreToolUse","step_begin","s","extra","key",int(b.time.time()),
                      None,[str(self.root)],{str(self.root):("coding","unknown",sample,False,None,0,None)})
            packet,=[f for f in b.BASE.glob("*.json") if f.stat().st_size>2 and b.read(f)["seq"]==1 and b.read(f)["phase"]=="step_begin"]
            reduced=b.read(packet)
            self.assertTrue(reduced["partial"])
            self.assertEqual((reduced["gap"],reduced["objects"]),("transport",[]))
            packet.unlink()
            for event in ("UserPromptSubmit","PreToolUse","PostToolUse","Stop"):
                b.receive(client,dict(hook_event_name=event,session_id="fake",turn_id="one",
                        cwd=str(self.root),tool_use_id="fake",tool_name="Bash"))
        rows=[b.read(f) for f in sorted(b.BASE.glob("*.json")) if f.stat().st_size>2]
        for client in b.CLIENTS:
            seen=[e for e in rows if e["client"]==client]
            self.assertEqual([e["phase"] for e in seen],["begin","step_begin","step_end","end"])
            self.assertEqual([e["seq"] for e in seen],[1,2,3,4])
        self.assertFalse((b.BASE/"overflow").exists())

    def test_pressure_keeps_sequence_across_roots(self):
        from unittest.mock import patch
        from types import SimpleNamespace
        for gib,partial in ((1,True),(16,False)):
            with self.subTest(gib=gib), patch.object(b.os,"statvfs",return_value=SimpleNamespace(f_bavail=gib<<18,f_frsize=4096)):
                self.check_burst(partial)
            for f in b.BASE.iterdir():
                f.unlink()

    def check_burst(self,partial):
        names=[str(self.root),str(self.root.parent/"other")]
        sample=dict(version=1,fields="a"*900000)
        for i in range(6):
            b.enqueue("codex","PreToolUse","step_begin","s","turn",str(i),int(b.time.time()),
                      None,names,{k:("coding","unknown",sample,False,None,0,None) for k in names})
        rows=[b.read(f) for f in b.BASE.glob("*.json")]
        self.assertEqual(len(rows),12)
        for root in names:
            self.assertEqual(sorted(r["seq"] for r in rows if r["root"]==root),list(range(1,7)))
        self.assertEqual(any(r["gap"]=="transport" and r["partial"] for r in rows),partial)
        if not partial:
            self.assertTrue(all(not r["partial"] and "sample" in r["objects"] for r in rows))
        self.assertLessEqual(sum(f.stat().st_size for f in b.BASE.glob("*.sample")),(8 if partial else 64)<<20)
        self.assertFalse((b.BASE/"overflow").exists())

    def test_grouped_checkout(self):
        tree = b.HOME/"Worktrees/demo/group/topic"
        tree.mkdir(parents=True)
        (tree/".git").touch()
        (tree/"fixture/.git").mkdir(parents=True)
        self.assertEqual(b.receiver_workspace(str(tree/"fixture")),tree)
        self.assertIsNone(b.receiver_workspace(str(tree.parent)))
        alias = tree.parent/"alias"
        alias.symlink_to(tree)
        self.assertIsNone(b.receiver_workspace(str(alias)))
        (tree/".git").unlink()
        (tree/".git").symlink_to(self.root/".git")
        self.assertIsNone(b.receiver_workspace(str(tree/"fixture")))

    def test_large_review(self):
        # The old JSON stopped at ~370 objects. A large review must retain the
        # whole baseline on both sides, including file identities and lengths.
        self.client="codex"
        review=self.root/"review"/"session"/"überblick"
        review.mkdir(parents=True)
        for i in range(1480):
            group=review/("take-%02d"%(i%12))
            group.mkdir(exist_ok=True)
            out=group/("frame-%04d-%s.txt"%(i,["light","dusk","rain"][i%3]))
            if i%11 == 0:
                out.write_bytes(b"m"*(1+(i%17)*2048))
            else:
                out.touch()
        (review/"private.mov").touch()
        self.send("UserPromptSubmit",turn_id="one")
        for event in ("PreToolUse","PostToolUse"):
            row=self.send(event,turn_id="one",call_id="secret-a")
            self.assertFalse(row["partial"])
            self.assertLessEqual(len(b.encode(row)),64000)
            self.assertEqual(row["receiver"],56)
            self.assertIsNone(row["gap"])
            self.assertEqual(row["objects"]["count"],1480)
        for i in range(2500):
            (review/("mid-%04d.txt"%i)).touch()
        packages = review/"node_modules"
        packages.mkdir()
        (packages/"excluded.js").touch()
        for event in ("PreToolUse","PostToolUse"):
            row=self.send(event,turn_id="one",call_id="secret-wide")
            self.assertFalse(row["partial"])
            self.assertLessEqual(len(b.encode(row)),64000)
            ref=row["objects"]
            blob=(b.BASE/(ref["sample"]+".sample")).read_bytes()
            self.assertEqual(b.hashlib.sha256(blob).hexdigest(),ref["sha256"])
            self.assertEqual(json.loads(blob)["count"],3981)
            self.assertEqual(len(list(b.BASE.glob("*.sample"))),1)
        # Exceed the visit budget. Dropped observations must remain explicit.
        for i in range(13000):
            (review/("extra-%04d.txt"%i)).touch()
        row=self.send("PreToolUse",turn_id="one",call_id="secret-b")
        self.assertTrue(row["partial"])
        self.assertEqual(row["gap"],"index")
        self.assertLessEqual(len(b.encode(row)),64000)

    def test_link_does_not_authorize_an_observation(self):
        tree = self.root/"review"
        tree.mkdir()
        (tree/"linked").symlink_to(self.root)
        (tree/"sample").touch()
        self.send("UserPromptSubmit")
        row = self.send("PreToolUse",tool_use_id="id")
        self.assertFalse(row["partial"])
        self.assertEqual(row["excludedLinks"],1)
        self.assertEqual([o["path"] for o in row["objects"]],["review/sample"])

    def test_uncompressible_paths(self):
        # If arbitrary names alone exhaust the budget, keep the genuine
        # prefix only. Never describe a truncated set as complete.
        rows = [dict(path="review/"+b.hashed(str(i))+".txt",object=b.hashed(i)[:24],
                     generation=b.hashed(i,1)[:24],bytes=i*512,declared=False) for i in range(1480)]
        result,partial = b.wire_objects(rows,False)
        self.assertTrue(partial and 0 < len(result) < len(rows))
        self.assertEqual(result,rows[:len(result)])
        self.assertLessEqual(len(b.encode(result)),55000)

    def test_large_codex(self):
        self.client = "codex"
        begin = self.send("UserPromptSubmit",prompt="a"*2000000,turn_id="turn")
        start = self.send("PreToolUse",turn_id="turn",call_id="secret-a")
        end = self.send("PostToolUse",turn_id="turn",call_id="secret-a",
                        tool_response={"output":"a"*4000000,"turn_id":"other"})
        stop = self.send("Stop",turn_id="turn",last_assistant_message="b"*2000000)
        self.assertEqual([x["seq"] for x in (begin,start,end,stop)],[1,2,3,4])
        self.assertEqual(start["toolKey"],end["toolKey"])
        self.assertFalse(end["partial"] or end["ambiguous"])
        self.assertEqual(stop["turnKey"],begin["turnKey"])

    def test_followup(self):
        begin = self.send("UserPromptSubmit")
        pre = self.send("PreToolUse",tool_use_id="secret-a")
        repeated = self.send("UserPromptSubmit")
        other = self.send("PreToolUse",tool_use_id="secret-b")
        post = self.send("PostToolUse",tool_use_id="secret-a")
        failed = self.send("PostToolUseFailure",tool_use_id="secret-b")
        stop = self.send("Stop")
        for item in (pre,repeated,other,post,failed,stop):
            self.assertEqual(begin["turnKey"],item["turnKey"])
            self.assertFalse(item["ambiguous"])
        self.assertEqual(pre["toolKey"],post["toolKey"])
        self.assertEqual(other["toolKey"],failed["toolKey"])
        self.assertNotEqual(other["toolKey"],post["toolKey"])
        self.assertNotEqual(self.send("UserPromptSubmit")["turnKey"],stop["turnKey"])

    def test_without_initial_root(self):
        for _ in range(2):
            b.receive("claude",dict(hook_event_name="UserPromptSubmit",session_id="secret-session",cwd=str(b.HOME)))
        pre = self.send("PreToolUse",tool_use_id="secret-a")
        post = self.send("PostToolUse",tool_use_id="secret-a")
        self.assertFalse(pre["ambiguous"] or post["ambiguous"])
        self.assertEqual(pre["toolKey"],post["toolKey"])

    def test_no_id(self):
        self.send("UserPromptSubmit")
        pre = self.send("PreToolUse")
        self.assertTrue(self.send("PostToolUse",agent_id="other")["ambiguous"])
        self.assertTrue(self.send("PostToolUse",session_id="other")["ambiguous"])
        self.assertTrue(self.send("PostToolUse",tool_input={"command":"pwd"})["ambiguous"])
        post = self.send("PostToolUseFailure")
        self.assertEqual(pre["toolKey"],post["toolKey"])
        self.assertTrue(pre["partial"] and post["partial"])
        self.assertFalse(pre["ambiguous"] or post["ambiguous"])
        self.assertTrue(self.send("PostToolUse")["ambiguous"])
        self.assertTrue(self.send("PreToolUse",session_id=None)["ambiguous"])
        self.assertTrue(self.send("PreToolUse",tool_input={})["ambiguous"])
        self.send("Stop")
        self.send("UserPromptSubmit")
        self.assertTrue(self.send("PostToolUse")["ambiguous"])

    def test_single_sided_ids(self):
        for before, after in (("secret-A",None),(None,"secret-B")):
            first = self.send("PreToolUse",tool_use_id=before)
            last = self.send("PostToolUse",tool_use_id=after)
            self.assertEqual(first["toolKey"],last["toolKey"])
            self.assertTrue(last["partial"])
            self.assertFalse(last["ambiguous"])
        self.send("PreToolUse")
        self.send("UserPromptSubmit")
        self.assertTrue(self.send("PostToolUse")["ambiguous"])
        self.assertTrue(self.send("PreToolUse",tool_input={"cwd":"/tmp"})["ambiguous"])

    def test_exact_completion_unblocks_only_its_own_slot(self):
        first = self.send("PreToolUse",tool_use_id="secret-first")
        self.send("UserPromptSubmit")
        self.send("UserPromptSubmit")
        self.assertTrue(self.send("PostToolUse")["ambiguous"])
        other = self.send("PostToolUse",tool_use_id="secret-other")
        self.assertNotEqual(first["toolKey"],other["toolKey"])
        self.assertTrue(self.send("PostToolUse")["ambiguous"])
        last = self.send("PostToolUse",tool_use_id="secret-first")
        self.assertEqual(first["toolKey"],last["toolKey"])
        anon = self.send("PreToolUse")
        self.assertFalse(anon["ambiguous"])
        self.assertEqual(anon["toolKey"],self.send("PostToolUse")["toolKey"])

    def test_late_post_after_followup(self):
        for identity in ("secret-key",None):
            self.send("UserPromptSubmit")
            pre = self.send("PreToolUse",tool_use_id=identity)
            self.send("UserPromptSubmit")
            second = self.send("PreToolUse")
            self.assertTrue(second["ambiguous"])
            late = self.send("PostToolUse",tool_use_id=identity)
            self.assertNotEqual(second["toolKey"],late["toolKey"])
            if identity:
                self.assertEqual(pre["toolKey"],late["toolKey"])
                self.assertFalse(late["ambiguous"])
            else:
                self.assertTrue(late["ambiguous"])
            self.send("Stop")

    def test_parallel(self):
        self.send("PreToolUse")
        self.assertTrue(self.send("PreToolUse")["ambiguous"])
        self.assertTrue(self.send("PostToolUse")["ambiguous"])
        self.assertTrue(self.send("PostToolUse")["ambiguous"])
        first = self.send("PreToolUse",tool_call_id="secret-A")
        last = self.send("PostToolUse",tool_call_id="secret-A")
        self.assertFalse(last["ambiguous"])
        self.assertEqual(first["toolKey"],last["toolKey"])
        self.send("Stop")
        self.assertNotIn("pending",(b.BASE/"turns").read_text())


if __name__ == "__main__":
    os.umask(0o077)
    unittest.main()
