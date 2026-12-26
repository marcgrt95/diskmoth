#!/bin/bash
# Diagnose und Agentenbericht müssen aus historischen Scans dieselbe Einordnung liefern.
set -euo pipefail
binary=$1
work=$(mktemp -d /private/tmp/diskmoth-pfadwissen.XXXXXX)
trap 'rm -rf "$work"' EXIT
export DISKMOTH_HOME="$work/verlauf" DISKMOTH_WURZEL="$work/wurzel"
mkdir -p "$DISKMOTH_WURZEL"
dd if=/dev/urandom of="$work/basis" bs=1m count=40 2>/dev/null
dd if="$work/basis" of="$DISKMOTH_WURZEL/Alt.mov" bs=1m count=1 2>/dev/null
for folder in 'klein/game/mission_audio' 'game/mission_audio' '.cache/nord-voice/venv' 'Beispiel.fcpbundle/Ereignis/Render Files' 'unbekannt'; do
    mkdir -p "$DISKMOTH_WURZEL/$folder"
    # Ordner in der ersten Messliste halten, damit die Änderungen einzeln erscheinen.
    cp -c "$work/basis" "$DISKMOTH_WURZEL/$folder/bestand"
done
"$binary" erfassen >/dev/null
sleep 1
dd if="$work/basis" of="$DISKMOTH_WURZEL/Alt.mov" bs=1m 2>/dev/null
dd if="$work/basis" of="$DISKMOTH_WURZEL/klein/game/mission_audio/kurz.wav" bs=1m count=24 2>/dev/null
for file in 'game/mission_audio/stimme.wav' '.cache/nord-voice/venv/pakete' 'Beispiel.fcpbundle/Ereignis/Render Files/Frames' 'unbekannt/inhalt'; do
    cp -c "$work/basis" "$DISKMOTH_WURZEL/$file"
done
"$binary" erfassen >/dev/null
"$binary" diagnose --json > "$work/diagnose.json"
"$binary" assistent --json > "$work/assistent.json"
python3 - "$work" <<'PY'
import json, sys
from pathlib import Path
w = Path(sys.argv[1])
for changes in (json.loads((w/'diagnose.json').read_text())['diagnosis']['changes'],
                json.loads((w/'assistent.json').read_text())['changes']):
    rows = {Path(c['path']).name:c for c in changes}
    assert rows['mission_audio']['insight']['typeName'] == 'Projekt-Audio' and rows['mission_audio']['insight']['verdict'] == 'Behalten'
    assert rows['Alt.mov']['approx'] and rows['Alt.mov']['before'] == 0
    for name, verdict in [('Alt.mov','Behalten'),('stimme.wav','Behalten'),('pakete','Verwendung prüfen'),
                          ('Frames','In Final Cut verwalten'),('inhalt','Prüfen')]:
        insight = rows[name]['insight']
        assert insight['verdict'] == verdict, (name, insight)
        assert all(insight[k] for k in ('typeName','reason','step'))
print('Fünf Pfadarten, Erfassungsgrenze und Übereinstimmung von Diagnose und Agentenbericht geprüft.')
PY
