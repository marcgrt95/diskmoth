"""Builds two tiny programs and lets the judge face invented traps in an own folder."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())
with tempfile.TemporaryDirectory(dir="/private/tmp",prefix="diskmoth-stapel.") as folder:
    base = Path(folder)
    (base/"tree").mkdir()
    env = dict(os.environ,DISKMOTH_HOME=str(base/"history"),DISKMOTH_WURZEL=str(base/"tree"),DISKMOTH_TAGE="5",
               GIT_CONFIG_GLOBAL="/dev/null",GIT_CONFIG_NOSYSTEM="1")
    for n in ("1","2"):
        (base/f"p{n}.c").write_text(f"int main(void){{return {n};}}\n")
        subprocess.run(["/usr/bin/xcrun","clang","-o",base/f"p{n}",base/f"p{n}.c"],check=True)
        env["PROBE_"+n] = str(base/f"p{n}")
    # The third one also runs on Intel.
    subprocess.run(["/usr/bin/xcrun","clang","-arch","arm64","-arch","x86_64","-o",base/"p3",base/"p1.c"],check=True)
    env["PROBE_3"] = str(base/"p3")
    p = subprocess.run([binary],env=env,text=True,timeout=900)
sys.exit(p.returncode)
