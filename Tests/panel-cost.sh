#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $1 =~ ^[0-9a-f]{40}$ && $1 == "$(cat .build/review/basis.txt)" ]]
git cat-file -e "$1^{commit}"
umask 077
trial=$(mktemp -d /private/tmp/dm-panel-cost.XXXXXXXX)
trap 'rm -rf "$trial"' EXIT
mkdir "$trial/old"
git archive "$1" Sources | tar -xf - -C "$trial/old"
for label in old new; do
    code=Sources
    if [[ $label == old ]]; then code="$trial/old/Sources"; fi
    files=()
    for f in "$code"/*.swift; do [[ $f == */main.swift ]] || files+=("$f"); done
    xcrun swiftc -O -j 4 -module-cache-path "$trial/cache" -import-objc-header "$code/System.h" \
      "${files[@]}" Tests/HealthFixture.swift Tests/PanelCost.swift -o "$trial/$label-cost"
done
for block in 0 1 2 3; do
    label=new
    if [[ $block == 0 || $block == 3 ]]; then label=old; fi
    export DISKMOTH_HOME="$trial/history$block" DISKMOTH_WURZEL="$trial/tree$block"
    mkdir "$DISKMOTH_HOME" "$DISKMOTH_WURZEL"
    "$trial/$label-cost" "$label" > ".build/review/panel-$block.json"
done
python3 -B - <<'PY'
import json, statistics as s
data=[json.load(open(f".build/review/panel-{i}.json")) for i in range(4)]
ok=True
for changed in (0,1):
    def series(i,key):
        return [r[key] for r in data[i] if r["changed"]==changed]
    ref=[s.median(series(i,"cpu")) for i in (0,3)]
    noise=abs(ref[0]/ref[1]-1)
    print("changed",changed,"noise",noise)
    ok &= noise<=.10
    for i,j in [(0,3),(1,2)]:
        cpu=series(i,"cpu")+series(j,"cpu")
        wall=sorted(series(i,"wall")+series(j,"wall"))
        assert len(cpu)==len(wall)==100
        print("candidate",bool(i),"cpu median",s.median(cpu),"mean",s.mean(cpu),"p95 duration",wall[94])
        if i==0:
            reference=s.mean(cpu)
        else:
            ok &= s.median(cpu)<=(50 if changed else 10) and wall[94]<=(150 if changed else 35)
            if changed: ok &= s.mean(cpu)<=reference+25
raise SystemExit(0 if ok else 1)
PY
