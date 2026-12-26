"""An invented home folder in which packages pile up in places and under names no rule knows.

Every case says what has to be found, what may go and what has to stay. Dates lie in the past,
so nothing has to wait. Only invented names and random bytes.
"""
import ctypes
import os
from pathlib import Path
import plistlib
import random
import subprocess
import threading

MIB = 1024*1024
DAY = 86_400
_libc = ctypes.CDLL(None,use_errno=True)

class _List(ctypes.Structure):
    _fields_ = [("count",ctypes.c_ushort),("reserved",ctypes.c_ushort),("common",ctypes.c_uint32),("volume",ctypes.c_uint32),
                ("dir",ctypes.c_uint32),("file",ctypes.c_uint32),("fork",ctypes.c_uint32)]
class _Time(ctypes.Structure):
    _fields_ = [("sec",ctypes.c_long),("nsec",ctypes.c_long)]

def born(path,at):
    """Sets the creation date and the last change of one item."""
    attrs, value = _List(5,0,0x200,0,0,0,0), _Time(int(at),0)
    os.utime(path,(at,at),follow_symlinks=False)
    if _libc.setattrlist(os.fsencode(path),ctypes.byref(attrs),ctypes.byref(value),ctypes.sizeof(value),1):
        raise OSError(ctypes.get_errno(),"setattrlist",str(path))

def arrive(path,at):
    """The whole package arrived at this moment and was never touched again."""
    path = Path(path)
    if path.is_dir() and not path.is_symlink():
        for folder,_,files in os.walk(path,topdown=False):
            for name in files: born(os.path.join(folder,name),at)
            born(folder,at)
    else: born(path,at)

def program(tmp):
    """One tiny program, compiled once. Every build links it with data of its own, so real programs differ."""
    source, part = Path(tmp)/"leer.c", Path(tmp)/"leer.o"
    source.write_text("int main(void) { return 0; }\n")
    subprocess.run(["/usr/bin/xcrun","clang","-Os","-c","-o",part,source],check=True,capture_output=True)
    return part

def link(code,target,seed,mib):
    data = Path(code).parent/f"daten-{threading.get_ident()}"
    data.write_bytes(random.Random(seed).randbytes(mib*MIB))
    subprocess.run(["/usr/bin/xcrun","clang","-o",target,code,f"-Wl,-sectcreate,__DATEN,__daten,{data}"],check=True,capture_output=True)
    data.unlink()

def app(path,code,identifier,version,mib=16,extra=None,sign=True,shared=b""):
    """A build with its own data. `extra` maps names in Resources to content."""
    name, inner = Path(path).stem, Path(path)/"Contents"
    for folder in ("MacOS","Resources"): (inner/folder).mkdir(parents=True)
    link(code,inner/"MacOS"/name,f"{identifier}{version}",mib)
    (inner/"Info.plist").write_bytes(plistlib.dumps(dict(CFBundleIdentifier=identifier,CFBundleExecutable=name,CFBundleName=name,
        CFBundleShortVersionString=str(version),CFBundlePackageType="APPL")))
    (inner/"PkgInfo").write_bytes(b"APPL????")
    if shared: (inner/"Resources/gemeinsam.bin").write_bytes(shared)
    for item,data in (extra or {}).items(): (inner/"Resources"/item).write_bytes(data)
    if sign: subprocess.run(["/usr/bin/codesign","--force","--timestamp=none","-s","-",path],check=True,capture_output=True)
    return Path(path)

def pack(target,source):
    subprocess.run(["/usr/bin/ditto","-c","-k","--norsrc","--noextattr","--keepParent",source,target],check=True,capture_output=True)
    return Path(target)

WORDS = ["amber","birke","cirrus","delta","efeu","fjord","granit","hagel","indigo","juniper","pendel","linde","mohn","nebel","opal","pinie"]

def build(root,tmp,now):
    """Returns name -> dict(place, go, stay). `place` is None where no stack may appear."""
    code, cases = program(tmp), {}
    root = Path(root)
    def at(days,hours=0): return int(now-days*DAY-hours*3600)
    git = lambda *a: subprocess.run(["/usr/bin/git","-c","user.email=test@example.invalid","-c","user.name=Test",*map(str,a)],check=True,capture_output=True,
                                    env=dict(os.environ,GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1"))

    # 1. Check runs in a folder no list knows, every run under another name.
    place = root/"Werkstatt/ablage7"; go = set(); stay = set()
    for i,word in enumerate(WORDS):
        run = place/f"{word}{'-neu' if i%3 else ''}"
        a = app(run/"ergebnis/Kompass.app",code,"test.beispiel.kompass",i,sign=i != 4,shared=b"\x01"*MIB,
                extra={"liesmich.md":b"Von Hand notiert"} if i == 5 else None)
        (run/"protokoll.txt").write_text(f"Lauf {i}\n"); (run/"bild.png").write_bytes(random.Random(i).randbytes(20_000))
        if i == 6: (run/"notiz.md").write_text("Nur hier.\n"); stay.add(run/"notiz.md")
        arrive(run,at(30-i))
        (go if i < 13 and i != 5 else stay).add(a)
    cases["Läufe unter immer neuen Namen"] = dict(place=place,go=go,stay=stay)

    # 2. Leftovers of a sandboxed program. The two youngest are not old enough.
    place = root/"Library/Containers/test.beispiel.pruefer/Data/tmp"; go = set(); stay = set()
    for i in range(14):
        item = place/f"Entwurf-{random.Random(i).randbytes(6).hex()}"
        # Only what a compiler wrote is a leftover without doubt.
        item.mkdir(parents=True); (item/"teil.o").write_bytes(bytes.fromhex("cffaedfe0c00000100000000")+random.Random(100+i).randbytes(24*MIB))
        days = 20-i if i < 12 else 14-i
        arrive(item,at(days,1)); (go if i < 11 else stay).add(item)
    cases["Reste im Container"] = dict(place=place,go=go,stay=stay)

    # 3. Builds that lie unpacked beside their archive.
    place = root/"Basteln/ausgabe"; go = set(); stay = set()
    for i in range(7):
        item = place/f"stand {i+1}"
        a = app(item/"Lupe.app",code,"test.beispiel.lupe",i,mib=26)
        z = pack(item/"Lupe.zip",a); arrive(item,at(25-2*i))
        (go if i < 4 else stay).update([a,z])
    cases["App und ZIP daneben"] = dict(place=place,go=go,stay=stay)

    # 4. One product in five unrelated places. No folder shows a pile.
    go = set(); stay = set()
    for i,where in enumerate(["Basteln/alt","Dokumente/Kunde A","Werkstatt/export","Basteln/probe/mac","Desktop/zum Testen","Werkstatt/letzte"]):
        a = app(root/where/"Zirkel.app",code,"test.beispiel.zirkel",i,mib=60)
        arrive(a,at(18-i)); (go if i < 3 else stay).add(a)
    cases["Ein Produkt an vielen Orten"] = dict(place="product",go=go,stay=stay)

    # 5. A pile without any proof. It has to be shown and nothing may be offered.
    place = root/"Mitschnitte/roh"; stay = set()
    for i in range(12):
        item = place/f"sitzung_{1000+37*i}"; item.mkdir(parents=True)
        (item/"spur.bin").write_bytes(random.Random(200+i).randbytes(28*MIB)); (item/"plan.json").write_text("{}")
        arrive(item,at(24-i)); stay.add(item)
    cases["Stapel ohne Beweis"] = dict(place=place,go=set(),stay=stay)

    # Nothing below may appear as a stack.
    films = root/"Desktop/Videos"; films.mkdir(parents=True)
    for i in range(9): (films/f"Urlaub {i}.mov").write_bytes(random.Random(300+i).randbytes(32*MIB)); arrive(films/f"Urlaub {i}.mov",at(28-i))
    cases["Persönliche Videos"] = dict(place=None,under=films,go=set(),stay=set(films.iterdir()))
    code_root = root/"Documents/Code-Projekte"
    for i in range(6):
        repo = code_root/f"projekt{i}"; repo.mkdir(parents=True)
        (repo/"daten.bin").write_bytes(random.Random(400+i).randbytes(48*MIB)); git("init","-q",repo); git("-C",repo,"add","."); git("-C",repo,"commit","-qm","stand")
        arrive(repo,at(27-i))
    cases["Ordner voller Projekte"] = dict(place=None,under=code_root,go=set(),stay={code_root/f"projekt{i}" for i in range(6)})
    once = root/"Entpackt/paket"; once.mkdir(parents=True)
    for i in range(10): (once/f"teil-{i}.bin").write_bytes(random.Random(500+i).randbytes(30*MIB)); born(once/f"teil-{i}.bin",at(12)+i)
    cases["Auf einmal entpackt"] = dict(place=None,under=once,go=set(),stay=set(once.iterdir()))
    works = root/"Werkzeug/dienst"; works.mkdir(parents=True)
    for i,name in enumerate(["index","modelle","verlauf","ablage","zustand"]):
        (works/name).mkdir(); (works/name/"daten.bin").write_bytes(random.Random(600+i).randbytes(60*MIB))
        born(works/name/"daten.bin",at(1)); born(works/name,at(26-i))
        os.utime(works/name,(at(0,5),at(0,5)))
    cases["Teile eines Programms"] = dict(place=None,under=works,go=set(),stay=set(works.iterdir()))
    return cases
