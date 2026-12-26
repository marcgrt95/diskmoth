"""Exercise the real 3.1 writer and 3.2 migration in disposable artificial stores."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

os.umask(0o077)
old, new = map(lambda value: Path(value).resolve(), sys.argv[1:3])
assert all(".build" in app.parts and app.name == "DiskMoth" for app in (old, new))


def load(app, op, *args):
    p = subprocess.run([app, "agent", op, *args, "--json"], env=env, capture_output=True, timeout=30)
    assert p.returncode in (0, 3, 4, 5), (op, p.stdout[:300], p.stderr[:300])
    return json.loads(p.stdout)


def open_writer(app):
    # There is no snapshot or candidate. This can only initialize the local database.
    result = load(app, "prepare", "--snapshot", "absent", "--candidate", "absent", "--request-id", "init")
    assert result["ok"] is False


for stage in ("checking", "awaitingConfirmation", "executing", "settling", "interrupted"):
    with tempfile.TemporaryDirectory(prefix="diskmoth-upgrade.", dir="/private/tmp") as tmp:
        base = Path(tmp)
        root, home = base/"root", base/"history"
        root.mkdir()
        home.mkdir()
        env = dict(os.environ, DISKMOTH_HOME=str(home), DISKMOTH_WURZEL=str(root))
        assert load(old, "capabilities")["data"]["schema"] == 5
        open_writer(old)
        file = home/"agent/state.sqlite"
        assert file.is_file()
        with sqlite3.connect(file) as db:
            assert db.execute("PRAGMA user_version").fetchone() == (5,)
            archive = db.execute("SELECT archiveID FROM meta").fetchone()[0]
            db.execute("INSERT INTO resolutions(id,state,revision,baselineFree,targetFree) VALUES('ongoing','examining',8,20,50)")
            db.execute("INSERT INTO preferences(id,scope,selector,effect,revision) VALUES('photos','path',?,'keep',1)", (str(root/"original"),))
            paths = [str(root/"tmp"/name) for name in ("first", "second")]
            items = [dict(candidateID=str(i), path=path, kind="tmp", allocated=4096, manifestDigest="absent",
                          stamp=dict(device=1, inode=i+10, modified=1, nanoseconds=0)) for i, path in enumerate(paths)]
            started = stage in ("executing", "interrupted")
            payload = dict(id="p", archiveID=archive, build="3", requestID="r", requestDigest="d", snapshotID="s",
                           createdAt=10, expiresAt=610, policyRevision=0, policyDigest="p", rulesVersion=1,
                           actionID="act", title="trial", items=items, state=stage, revision=1, removed=[], refused=[],
                           unknown=paths[:1] if started else [])
            db.execute("INSERT INTO plans(id,state,revision,result,actionID) VALUES('p',?,1,?,'act')",
                       (stage, json.dumps(payload)))
            for i, path in enumerate(paths):
                db.execute("INSERT INTO plan_items(planID,candidateID,path,device,inode,manifestDigest) VALUES('p',?,?,1,?,'absent')",
                           (str(i), path, i+10))
            db.execute("""INSERT INTO artifacts(id,canonicalPath,generation,kind,purpose,reviewState,lastSeen,retain)
                          VALUES('A_demo',?,'g','test-log','demo','pending',17,'until-review')""", (str(root/"review"),))
        # A conflicting table forces a DDL error after several successful CREATEs.
        # The whole 5→6 transaction must roll back, including plan state changes.
        if stage=="checking":
            with sqlite3.connect(file) as db:
                db.execute("CREATE TABLE clone_items(dummy TEXT)")
            assert not load(new,"prepare","--snapshot","absent","--candidate","absent","--request-id","fail")["ok"]
            with sqlite3.connect(file) as db:
                assert db.execute("PRAGMA user_version").fetchone()==(5,)
                assert db.execute("SELECT state FROM plans WHERE id='p'").fetchone()==(stage,)
                assert not db.execute("SELECT name FROM sqlite_master WHERE name='provider_readings'").fetchall()
                db.execute("DROP TABLE clone_items")
        for _ in range(2):
            open_writer(new)
            assert load(new, "reviews")["data"]["total"] == 1
            with sqlite3.connect(file) as db:
                assert db.execute("PRAGMA user_version").fetchone() == (6,)
                assert db.execute("SELECT archiveID FROM meta").fetchone() == (archive,)
                assert db.execute("SELECT state FROM plans WHERE id='p'").fetchone() == ("interrupted",)
                assert db.execute("SELECT path FROM plan_claims").fetchall() == ([(paths[0],)] if started else [])
                assert db.execute("SELECT id,state,revision,baselineFree,targetFree FROM resolutions").fetchall()==[("ongoing","examining",8,20,50)]
                assert db.execute("SELECT effect,selector FROM preferences").fetchall()==[("keep",str(root/"original"))]
                assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
                assert not db.execute("PRAGMA foreign_key_check").fetchall()
            assert not list(root.iterdir())
        print("3.1 → 3.2", stage, "OK")
