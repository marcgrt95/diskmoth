"""Private temporary fixture. Real CLI, MCP, receipt ownership and path-scoped locks."""
import json
import os
from pathlib import Path
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0,str(Path.cwd()/"Tests"))
from mcp_client import Client
binary = str(Path(sys.argv[1]).resolve())
assert Path(binary).name == "DiskMoth"
prefix = "DISKMOTH"

def cli(*args):
    return json.loads(subprocess.check_output([binary,*map(str,args),"--json"],timeout=45))

def tiff(camera=False):
    # 1x1 uncompressed grayscale fixture, no real photos.
    tags = [(256,4,1),(257,4,1),(258,3,8),(259,3,1),(262,3,1),
            (273,4,122),(277,3,1),(278,4,1),(279,4,1)]
    if camera:
        tags[5]=(273,4,134)
        tags.insert(5,(271,2,0x414141))
    return b"II*\0"+struct.pack("<IH",8,len(tags))+b"".join(
        struct.pack("<HHII",tag,kind,4 if tag==271 else 1,value) for tag,kind,value in tags)+bytes(6)

with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="dm-project-") as tmp:
    root = Path(tmp)/"root"
    home = Path(tmp)/"history"
    for field,value in [("HOME",home),("WURZEL",root),("RUHE",0)]:
        os.environ[prefix+"_"+field] = str(value)
    os.environ.update(GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1",DISKMOTH_LANGUAGE="de")
    repo=root/"Documents/Code-Projekte/demo"
    repo.mkdir(parents=True)
    for args in [["init","-q"],["commit","--allow-empty","-qm","initial"]]:
        subprocess.run(["git","-C",repo,"-c","user.name=Test","-c","user.email=t@example.invalid",*args],check=True)
    (repo/".git/info/exclude").write_text("review/\n")
    area=repo/"review"/"lab"
    out=area/"export"/"generated.tif"
    out.parent.mkdir(parents=True)
    old=area/"original.tif"
    old.write_bytes(tiff())
    def make(n,body):
        bundle=area/"deep"/n/"Test.app"/"Contents"
        (bundle/"MacOS").mkdir(parents=True)
        (bundle/"Info.plist").write_bytes(b"fixture")
        (bundle/"MacOS"/"Test").write_bytes(body)
        return bundle.parent
    one=make("run-a",b"1234")
    two=make("run-b",b"1234")
    other=make("run-c",b"1235")
    subprocess.run([binary,"erfassen"],check=True,stdout=subprocess.DEVNULL)
    client=Client("2025-11-25")
    def start(key):
        return client.tool("session_start",dict(root=str(repo),requestID=key,client="codex",task="test"))["sessionID"]
    def review():
        r=cli("loeschpruefung","--compare",area)
        assert not r["eligibleForDialog"],r
        return r["projectReview"]
    def claim(file,**kwargs):
        return client.tool("register",dict(session=sid,path=str(file),kind="review-evidence",purpose="synthetic-tiff-v1",retain="until-finish"),**kwargs)
    try:
        sid=start("owner-lab")
        out.write_bytes(tiff())
        claim(old,fail=True)
        bad=area/"fake.tif"
        bad.write_bytes(b"bad")
        claim(bad,fail=True)
        camera=area/"camera.tif"
        camera.write_bytes(tiff(True))
        claim(camera,fail=True)
        camera.unlink()
        (area/".DS_Store").touch()
        assert "projectReview" not in cli("loeschpruefung",area)
        def check_owner():
            plain=cli("loeschpruefung",area)
            assert plain["ownerReview"]=="project_rules_now" and not plain["eligibleForDialog"],plain
            for response in (cli("loeschpruefung","--compare",area),
                             cli("agent","check","--compare","--path",area)["data"]["items"][0],
                             client.tool("check",dict(paths=[str(area)],compare=True))["items"][0]):
                assert response["ownerReview"]=="project_rules_now" and not response["eligibleForDialog"],response
                copies=[x for x in response["projectReview"]["findings"] if x.get("keep")]
                assert len(copies)==1 and copies[0]["proof"]=="identical_app",response
                assert copies[0]["next"]=="verify_unused_copy" and copies[0].get("hold"),copies
        check_owner()
        (area/".keep").touch()
        assert "ownerReview" not in cli("loeschpruefung",area)
        assert not any(x.get("keep") for x in review()["findings"])
        (area/".keep").unlink()
        claim(out)
        client.tool("session_finish",dict(id=sid,outcome="succeeded"))
        check_owner()
        db=sqlite3.connect(home/"agent/state.sqlite")
        with db:
            db.execute("UPDATE sessions SET recheckAt=NULL WHERE endedAt IS NOT NULL")
        result=review()
        assert len(result["findings"])==2 and result["needingProof"]==2,result
        for row in result["findings"]:
            assert "hold" not in row,row
            if row["proof"]=="identical_app":
                assert {row["path"],row["keep"]}=={str(one),str(two)}
            else: assert row["path"]==str(out)
        for response in (cli("agent","check","--compare","--path",area)["data"],
                         client.tool("check",dict(paths=[str(area)],compare=True))):
            assert len(response["items"][0]["projectReview"]["findings"])==2,response
        queue=home/"hooks-v3"
        queue.mkdir(mode=0o700,exist_ok=True)
        marker=queue/"overflow"
        marker.touch(mode=0o600)
        for response in (cli("loeschpruefung","--compare",area),
                         cli("agent","check","--compare","--path",area)["data"]["items"][0],
                         client.tool("check",dict(paths=[str(area)],compare=True))["items"][0]):
            r=response["projectReview"]
            assert r["hookGap"] and r["next"]=="check_project_references",r
            assert len(r["findings"])==2 and all(not x.get("hold") for x in r["findings"]),r
            assert not response["eligibleForDialog"],response
        # Missing history must not mask known, path-specific pending work.
        queued=queue/"pending.json"
        queued.write_text(json.dumps(dict(eventID="event",client="codex",turnKey="turn",phase="step_begin",
            root=str(repo),task="coding",variant="unknown",outcome="open",hookVersion="3.0",seq=1,
            occurredAt=int(time.time()),partial=True,ambiguous=True,objects=[])))
        queued.chmod(0o600)
        pending=cli("loeschpruefung","--compare",area)
        assert pending["policy"]["reasonCodes"]==["session_uncertain"],pending
        assert not pending["eligibleForDialog"],pending
        queued.unlink()
        broken_event=queue/"bad.json"
        broken_event.write_text("{")
        broken_event.chmod(0o600)
        assert review()["hookGap"]
        broken_event.unlink()
        for broken in (home/"behalten.json",):
            broken.write_text("{")
            broken.chmod(0o600)
            blocked=cli("loeschpruefung","--compare",area)
            assert not blocked["eligibleForDialog"] and "projectReview" not in blocked,blocked
            broken.unlink()
        assert marker.exists()
        marker.unlink()
        assert not review()["hookGap"]
        witness=next(row["keep"] for row in result["findings"] if row.get("keep"))
        with db: db.execute("INSERT INTO plan_claims VALUES('demo','obj','g','k','p',?,?)",(int(time.time())+600,witness))
        assert not any(x.get("keep") for x in review()["findings"])
        with db: db.execute("DELETE FROM plan_claims")
        time.sleep(1.05)
        sid=start("stale-lab")
        now=int(time.time())
        with db:
            db.execute("UPDATE sessions SET state='uncertain',pid=999999,processStart='1',heartbeatAt=? WHERE id=?",(now-7200,sid))
            db.execute("INSERT OR REPLACE INTO contact_checks(sessionID,blocker,lastCheckedAt,nextCheckAt) VALUES(?,?,?,?)",(sid,"files_open",now,now+300))
        with (other/"Contents/Info.plist").open() as sibling:
            result=review()
            assert result["scopedSessions"]==1 and all("hold" not in x for x in result["findings"]),result
        # Outputs created by the uncertain task still need protection.
        make("new-d",b"4567")
        make("new-e",b"4567")
        assert any(x.get("hold") and x.get("next")=="verify_unused_copy" for x in review()["findings"])
        receipt=area/"legacy"/"test.tif"
        receipt.parent.mkdir()
        receipt.write_bytes(tiff())
        (receipt.parent/"log.txt").write_text("Raster 1x1 mit Retusche 0\nTIFF exakt 3\n")
        legacy=review()
        assert any(row["proof"]=="raster_log_only" and row["hold"]=="owner_proof_required"
                   and "privateBytes" not in row for row in legacy["findings"]),legacy
        (receipt.parent/"log.txt").unlink()
        (area/"link").symlink_to(area)
        assert review()["partial"]
        (area/"link").unlink()
        with out.open():
            assert any(x.get("hold")=="process_open" for x in review()["findings"])
        with db: db.execute("UPDATE contact_checks SET blocker='process_unknown'")
        assert all(x.get("hold") for x in review()["findings"])
        (one.parent/".keep").touch()
        out.write_bytes(tiff())
        assert not any(x.get("path") in [str(one),str(two),str(out)] for x in review()["findings"])
        assert old.exists() and one.exists() and two.exists()
        db.close()
    finally: client.close()
print("Project review OK")
