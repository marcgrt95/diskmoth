#!/bin/bash
# Prüft Auswertung und CLI in einem Testordner mit eigenem Verlauf: Zuwachs, Sparse-Datei,
# neu freigegebener Ordner, blockierender Ordner, geschützter Worktree, Vorher-nachher-Messung.
set -euo pipefail
binary=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
work=$(mktemp -d /private/tmp/diskmoth-pruefung.XXXXXX)
root="$work/wurzel"
export DISKMOTH_HOME="$work/verlauf" DISKMOTH_WURZEL="$root" DISKMOTH_GEDULD=2 DISKMOTH_RUHE=1
trap 'chmod -R u+rwx "$work" 2>/dev/null; if [[ -n ${holder:-} ]]; then kill "$holder" 2>/dev/null || true; fi; rm -rf "$work"' EXIT
mkdir -p "$root/Code-Projekte/demo" "$root/geheim" "$root/haengt/tief" "$root/tmp" "$root/Worktrees/demo"
dd if=/dev/urandom of="$root/geheim/bestand.bin" bs=1048576 count=120 2>/dev/null
dd if=/dev/urandom of="$root/haengt/tief/daten.bin" bs=1048576 count=40 2>/dev/null
chmod 000 "$root/geheim"

# Fehler müssen vor dem Öffnen des Verlaufs oder Starten eines Kindbefehls auf stderr erscheinen.
invalid() {
    local status=0
    "$binary" "$@" > "$work/ungueltig.out" 2> "$work/ungueltig.err" || status=$?
    [[ $status == 2 && -s "$work/ungueltig.err" && ! -s "$work/ungueltig.out" ]] || {
        printf 'Unerwartetes Ergebnis (%s) für %s\n' "$status" "$*" >&2
        exit 1
    }
}
for value in nan inf -inf 0 -2 keine-zahl 8761 1e307; do invalid diagnose --stunden "$value"; done
invalid diagnose --stunden
invalid projekte --stunden 0
invalid projekte --projekt
invalid projekte --stunden 25
invalid diagnose --von --json
invalid diagnose --bis 9223372036854775807
invalid diagnose --unbekannt
invalid unbekannter-befehl
DISKMOTH_HOME=relativ invalid --skript "$work/hier-gibt-es-kein-skript"
invalid messen --pfad -- /usr/bin/touch "$work/unerwartet"
invalid messen --falsch -- /usr/bin/touch "$work/unerwartet"
invalid erfassen --falsch
invalid vergleich name zweites-argument
invalid marke ''
invalid marke name ''
invalid vergleich ''
invalid messen --pfad '' -- /usr/bin/touch "$work/unerwartet"
test ! -e "$work/unerwartet"
test ! -e "$DISKMOTH_HOME"
status=0
"$binary" messen --pfad "$root" -- /bin/sh -c 'printf "%s\n" "$@" > "$0"; exit 7' \
    "$work/kind.txt" --json --pfad 'Pfad mit Leerzeichen' '' -- > "$work/messen.txt" || status=$?
[[ $status == 7 ]]
printf '%s\n' --json --pfad 'Pfad mit Leerzeichen' '' -- > "$work/erwartet.txt"
cmp "$work/kind.txt" "$work/erwartet.txt"
grep -q 'Freier Platz' "$work/messen.txt"
status=0
"$binary" messen --json --pfad "$root" -- /bin/sh -c 'printf "%s\n" Standardausgabe; printf "%s\n" Fehlerausgabe >&2; kill -TERM "$$"' \
    > "$work/messen.json" 2> "$work/messen.err" || status=$?
[[ $status == 143 ]]
grep -Fxq Standardausgabe "$work/messen.err"
grep -Fxq Fehlerausgabe "$work/messen.err"
python3 -c 'import json,os,sys; assert os.path.samefile(json.load(open(sys.argv[1]))["roots"][0]["path"], sys.argv[2])' "$work/messen.json" "$root"
printf '%s\n' 'CLI lehnt ungültige Argumente ab. Kindargumente und Exitcode bleiben erhalten.'

# Git-Repository mit einem aktiven Worktree: lokale Änderung und ein Prozess darin.
git init -q "$root/Code-Projekte/demo"
git -C "$root/Code-Projekte/demo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m start
git -C "$root/Code-Projekte/demo" worktree add -q "$root/Worktrees/demo/aktiv" -b aktiv
dd if=/dev/urandom of="$root/Worktrees/demo/aktiv/arbeit.bin" bs=1048576 count=80 2>/dev/null
(cd "$root/Worktrees/demo/aktiv" && exec sleep 600) & holder=$!

"$binary" erfassen >/dev/null
sleep 1
first=$(date +%s)
sleep 1

# Zuwachs, Sparse-Datei, Freigabe des gesperrten Ordners, blockierender Ordner.
"$binary" marke lauf "$root/Code-Projekte" >/dev/null
mkdir -p "$root/Code-Projekte/demo/.next" "$root/tmp/pruef-1/node_modules" "$root/tmp/pruef-2/node_modules"
dd if=/dev/urandom of="$root/Code-Projekte/demo/.next/build.bin" bs=1048576 count=300 2>/dev/null
dd if=/dev/urandom of="$root/tmp/pruef-1/node_modules/paket.bin" bs=1048576 count=210 2>/dev/null
dd if=/dev/urandom of="$root/tmp/pruef-2/node_modules/paket.bin" bs=1048576 count=210 2>/dev/null
mkfile -n 4g "$root/Code-Projekte/demo/abbild.raw"
dd if=/dev/urandom of="$root/Code-Projekte/demo/abbild.raw" bs=1048576 count=64 conv=notrunc 2>/dev/null
chmod 700 "$root/geheim"
# APFS kann für dieselbe Dateigröße zusätzliche Blöcke reservieren.
# Erwartete Werte unmittelbar vor dem Vollscan über stat ermitteln.
python3 - "$root" "$work/blockzahlen.json" <<'PYBLOCKS'
import json, os, sys
from pathlib import Path
root = Path(sys.argv[1])
files = {'build': 'Code-Projekte/demo/.next/build.bin', 'sparse': 'Code-Projekte/demo/abbild.raw',
         'tmp1': 'tmp/pruef-1/node_modules/paket.bin', 'tmp2': 'tmp/pruef-2/node_modules/paket.bin'}
with open(sys.argv[2], 'w') as out:
    json.dump({key: os.stat(root / path).st_blocks * 512 for key, path in files.items()}, out)
PYBLOCKS
DISKMOTH_TEST_BLOCKADE="$root/haengt" "$binary" erfassen >/dev/null
sleep 1
"$binary" diagnose --von "13.01. 12:45" --bis "13.01. 13:15" --json > "$work/minute.json"
python3 -B - "$work/minute.json" <<'PYTIME'
import datetime, json, sys
interval = json.load(open(sys.argv[1]))
assert interval["to"] - interval["from"] == 1800
assert datetime.datetime.fromtimestamp(interval["from"]).time() == datetime.time(12,45), interval["from"]
PYTIME
"$binary" diagnose --json --von "$first" --bis "$(date +%s)" > "$work/diagnose.json"
"$binary" diagnose --von "$first" --bis "$(date +%s)" > "$work/diagnose.txt"
"$binary" assistent --json > "$work/blockiert-agent.json"
"$binary" vergleich lauf --json > "$work/vergleich.json"
"$binary" empfehlungen --json > "$work/empfehlungen.json"

python3 - "$work" "$root" <<'PY'
import json, sys
work, root = sys.argv[1], sys.argv[2]
M = 1048576
report = json.load(open(work + '/diagnose.json'))
d = report['diagnosis']
blocks = json.load(open(work + '/blockzahlen.json'))
changes = {c['path']: c for c in d['changes']}
# Zuwachs: der neue Build-Ordner erscheint als ein Befund mit seiner ganzen Größe.
build = changes[root + '/Code-Projekte/demo/.next']
assert blocks['build'] <= build['amount'] < blocks['build'] + 2*M, build
# Sparse-Datei: 4 GiB adressiert, gezählt werden nur die 64 MiB belegter Blöcke.
sparse = changes[root + '/Code-Projekte/demo/abbild.raw']
assert blocks['sparse'] == sparse['amount'] < 128*M and sparse['logical'] == 4*1024*M, sparse
# Neu freigegebener Ordner: kein Zuwachs, sondern geänderter Zugriff mit 120 MiB.
assert not any(p.startswith(root + '/geheim') for p in changes), list(changes)
opened = [c for c in d['coverage'] if c['path'] == root + '/geheim']
assert opened and opened[0]['change'] == 'lesbar' and opened[0]['bytes'] >= 120*M, d['coverage']
# Blockierender Ordner: gemeldet, 40 MiB nicht als Freigabe gezählt, Rest des Scans vollständig.
stalled = [c for c in d['coverage'] if c['path'] == root + '/haengt']
assert stalled and stalled[0]['change'] == 'blockiert', d['coverage']
assert not any(c['path'].startswith(root + '/haengt') for c in d['shrunk']), d['shrunk']
assert root + '/tmp/pruef-1' in changes and root + '/tmp/pruef-2' in changes, list(changes)
coverage = json.load(open(work + '/blockiert-agent.json'))['coverage']
assert coverage['blocked'] == 1 and coverage['denied'] == 0 and coverage['skipped'] == 0, coverage
assert coverage['examples'][0]['path'] == root + '/haengt' and coverage['examples'][0]['reason']
assert report['freshness']['scanComplete'] is False and report['freshness']['blocked'] == [root + '/haengt']
# Nettozuwachs ohne den freigegebenen und ohne den blockierten Ordner.
assert abs(d['growth'] - sum(blocks.values())) < 2*M, d['growth']
assert d['quality'] == 'eingeschränkt', d['quality']

# Vorher-nachher-Messung für einen Ordner.
compare = json.load(open(work + '/vergleich.json'))
part = compare['roots'][0]
assert abs(part['change'] - blocks['build'] - blocks['sparse']) < 2*M, part
assert any(c['path'].endswith('/.next') for c in part['changes']), part['changes']

# Empfehlungen: aktiver Worktree geschützt, ruhende Prüfordner löschbar, jeder Ordner einmal.
advice = json.load(open(work + '/empfehlungen.json'))
every = advice['measures'] + advice['protected']
tree = [m for m in every if m['kind'] == 'worktree'][0]
member = tree['members'][0]
assert tree['verdict'] == 'geschützt' and tree['action'] != 'delete' and member['verdict'] == 'geschützt', tree
assert any('sleep' in r for r in member['reasons']), member['reasons']
tmp = [m for m in every if m['kind'] == 'tmp'][0]
assert tmp['action'] == 'delete' and [x['verdict'] for x in tmp['members']] == ['neu erzeugbar'] * 2, tmp['members']
# Ein Ordnername allein reicht nicht: .next ohne Projektdatei und ohne Git-Ignore bleibt zum Sichten.
loose = [x for m in every if m['kind'] == 'build' for x in m['members']][0]
assert loose['verdict'] == 'sichten' and 'Belege' in loose['reasons'][0], loose
insight = build['insight']
assert insight['verdict'] == 'Sichten' and 'prüfen' in insight['step'] and 'löschen' not in insight['step'], insight
assert abs(tmp['bytes'] - blocks['tmp1'] - blocks['tmp2']) < 2*M and tmp['estimate']['open'] is False, tmp
paths = [x['path'] for m in every for x in m['members']]
assert not any(a != b and b.startswith(a + '/') for a in paths for b in paths), paths
print('Zuwachs, Sparse-Datei, freigegebener Ordner, blockierender Ordner, Worktree-Schutz und Vorher-nachher-Messung geprüft.')
PY

# Der zuvor blockierte Ordner ist beim nächsten Scan eine bewusste Auslassung.
"$binary" erfassen > "$work/erfasst.txt"
"$binary" diagnose --json > "$work/ausgelassen.json"
"$binary" diagnose > "$work/ausgelassen.txt"
"$binary" assistent --json > "$work/ausgelassen-agent.json"
python3 - "$work" "$root/haengt" <<'PY'
import json, pathlib, sys
work, path = pathlib.Path(sys.argv[1]), sys.argv[2]
report = json.loads((work / 'ausgelassen.json').read_text())
fresh = report['freshness']
coverage = json.loads((work / 'ausgelassen-agent.json').read_text())['coverage']
assert coverage['denied'] == coverage['blocked'] == 0 and coverage['skipped'] == 1, coverage
assert coverage['examples'][0]['path'] == path
assert fresh['scanComplete'] is True and fresh['blocked'] == [] and fresh['denied'] == 0, fresh
assert [row['path'] for row in fresh['skipped']] == [path] and fresh['skipped'][0]['reason'], fresh
assert not any(entry['path'] == path for entry in fresh['accessChanged']), fresh
text = (work / 'ausgelassen.txt').read_text()
assert 'mit Auslassungen abgeschlossen' in text and 'Bewusst ausgelassen ' + path in text, text
assert 'Bewusst ausgelassen ' + path in (work / 'erfasst.txt').read_text()
print('Bewusste Auslassung in Text und JSON ausgewiesen, der Scan gilt als abgeschlossen.')
PY

# Ein überwiegend generierter Ordner enthält zusätzlich eine eigene Datei.
mkdir -p "$root/tmp/pruef-gemischt/node_modules"
cp -c "$root/tmp/pruef-1/node_modules/paket.bin" "$root/tmp/pruef-gemischt/node_modules/paket.bin"
printf '%s\n' 'Entwurf, der erhalten bleiben muss.' > "$root/tmp/pruef-gemischt/notizen.txt"
sleep 1
"$binary" erfassen > /dev/null
"$binary" empfehlungen --json > "$work/agent-empfehlungen.json"
python3 - "$work/agent-empfehlungen.json" "$root" <<'PY'
import json, sys
advice = json.load(open(sys.argv[1]))
members = {m['path']: m for p in advice['measures'] + advice['protected'] for m in p['members']}
assert members[sys.argv[2] + '/tmp/pruef-gemischt']['verdict'] == 'sichten', members
PY
"$binary" assistent --json > "$work/assistent.json"
"$binary" loeschpruefung --json "$root/tmp/pruef-1" > "$work/loeschbar.json"
"$binary" loeschpruefung --json "$root/tmp/pruef-gemischt" > "$work/gemischt.json"
"$binary" loeschpruefung --json "$root/Worktrees/demo/aktiv" > "$work/aktiv.json"
(cd "$root/tmp/pruef-2" && exec sleep 20) & writing=$!
sleep 1
"$binary" loeschpruefung --json "$root/tmp/pruef-2" > "$work/in-benutzung.json"
kill "$writing" 2>/dev/null || true
wait "$writing" 2>/dev/null || true
ln -s "$root/tmp/pruef-1" "$root/tmp/link"
"$binary" loeschpruefung --json "$root/tmp/link" > "$work/link.json"
printf '%s\n' 'Neu hinzugekommen, obwohl der alte Scan den Ordner als geeignet kannte.' > "$root/tmp/pruef-1/notizen.txt"
"$binary" loeschpruefung --json "$root/tmp/pruef-1" > "$work/geaendert.json"
python3 - "$work" "$root" <<'PY'
import json, pathlib, sys
work, root = pathlib.Path(sys.argv[1]), sys.argv[2]
load = lambda name: json.loads((work / (name + '.json')).read_text())
report = load('assistent')
changes = {c['path']: c for c in report['changes']}
assert root + '/tmp/pruef-gemischt' in changes, changes
assert report['scanFrom'] < report['scanTo'] <= report['at'], report
assert 'candidates' in report and all(c['requiresCheck'] for c in report['candidates']), report
assert load('loeschbar')['eligibleForDialog'] is True
for name in ('gemischt', 'aktiv', 'geaendert', 'in-benutzung', 'link'):
    result = load(name)
    assert result['eligibleForDialog'] is False and result['reasons'], result
assert any('In Benutzung' in reason for reason in load('in-benutzung')['reasons'])
assert pathlib.Path(root, 'tmp/pruef-1/node_modules/paket.bin').exists()
assert pathlib.Path(root, 'tmp/pruef-gemischt/notizen.txt').exists()
print('Agentenbericht, Einzelprüfung, Schutz unbekannter Inhalte und erneute Prüfung nach Änderungen bestanden.')
PY
