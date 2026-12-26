#!/bin/bash
# Doppelte Modellverweise und ein fehlendes Original in einer eigenen Testwurzel.
set -euo pipefail
binary=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
work=$(mktemp -d /private/tmp/diskmoth-medien.XXXXXX)
trap 'rm -rf "$work"' EXIT
export DISKMOTH_HOME="$work/archiv" DISKMOTH_WURZEL="$work/wurzel"
hub="$DISKMOTH_WURZEL/Demo's Mac/.cache/huggingface/hub"
library="$DISKMOTH_WURZEL/Film.fcpbundle"
event="$library/Ereignis"
export PATH="$work/bin:$PATH" HF_TEST_HUB="$hub"
mkdir -p "$event/Render Files" "$event/Transcoded Media/High Quality Media" "$event/Transcoded Media/Proxy Media" \
    "$event/Original Media" "$hub/shared" "$work/bin" "$DISKMOTH_WURZEL/Nord"
touch "$library/CurrentVersion.flexolibrary" "$event/Original Media/vorhanden.mov"
ln -s "$work/fehlendes-original.mov" "$event/Original Media/extern.mov"
for media in "Render Files" "Transcoded Media/High Quality Media" "Transcoded Media/Proxy Media"; do
    dd if=/dev/urandom of="$event/$media/clip" bs=1048576 count=17 2>/dev/null
done
dd if=/dev/urandom of="$hub/shared/blob" bs=1048576 count=65 2>/dev/null
for repo in ResembleAI--chatterbox Beispiel--Stimme; do
    mkdir -p "$hub/models--$repo/snapshots/version"
    ln -s ../../../shared/blob "$hub/models--$repo/snapshots/version/gewichte"
done
touch "$DISKMOTH_WURZEL/Nord/stimme.wav"
export HF_TEST_REPORT='[{"id":"model/ResembleAI/chatterbox","size":"3.2G"},{"id":"model/Beispiel/Stimme","size":"3.2G"},{"id":"dataset/Beispiel/Clips","size":"1G"}]'
"$binary" erfassen >/dev/null
"$binary" empfehlungen --json > "$work/belege.json"
HF_TEST_NO_REPORT=1 "$binary" empfehlungen --json > "$work/ohne.json"
python3 - "$work" <<'PY'
import json, pathlib, shlex, sys
work = pathlib.Path(sys.argv[1])
advice = json.loads((work/'belege.json').read_text())
measures = advice['measures'] + advice['protected']
final = {m['id'].split(':')[1]: m for m in measures if m['kind'] == 'fcp'}
assert set(final) == {'render', 'proxy', 'optimized'}, final
assert final['render']['verdict'] == 'neu erzeugbar'
assert all(m['action'] == 'app' for m in final.values())
for key in ('proxy', 'optimized'):
    assert final[key]['verdict'] == 'sichten' and final[key]['estimate']['open']
    assert all(m['verdict'] == 'sichten' for m in final[key]['members'])
assert len({m['members'][0]['path'] for m in final.values()}) == 3
models = [m for m in measures if m['kind'] == 'hf-model']
assert {m['members'][0]['label'] for m in models} == {'ResembleAI/chatterbox','Beispiel/Stimme'}, [(m['title'], m['evidence']) for m in measures]
for model in models:
    member, = model['members']
    assert '3.2G' in model['evidence'][0] and model['estimate']['open']
    assert not {'high','low'} & model['estimate'].keys() and model['id'] not in advice['plan']
    assert model['bytes'] < 1048576 and model['action'] == 'command'
    assert shlex.split(member['command']) == ['hf', 'cache', 'rm', 'model/'+member['label'], '--dry-run', '--cache-dir', str(pathlib.Path(member['path']).parent)]
assert not any('Nord/' in m['path'] for measure in measures for m in measure['members'])
fallback = json.loads((work/'ohne.json').read_text())['measures']
assert not any(m['kind'] == 'hf-model' for m in fallback)
cache, = [m for m in fallback if m['kind'] == 'hf-cache']
assert cache['estimate']['open'] and cache['verdict'] == 'sichten'
assert any('ResembleAI/chatterbox' in evidence for evidence in cache['evidence']), cache
assert cache['members'][0]['command'].startswith('hf cache ls --cache-dir ')
print('Renderdateien, getrennte Arbeitsmedien, Modellvorschau und geteilte Blöcke geprüft.')
PY
