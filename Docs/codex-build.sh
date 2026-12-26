#!/bin/bash
# DiskMoth 3.2 berechnet den Bedarf lokal. Dieser Wrapper startet den gewählten Build immer.
# Für einen Darstellungstest mit vorhandenem Export die Lesesperre aus Docs/analysis.md verwenden.
# In einem Git-Projekt ausführen. Nur den von dir gewählten lokalen Build starten.
set -euo pipefail
sp="${DISKMOTH_BIN:-$HOME/Applications/DiskMoth.app/Contents/MacOS/DiskMoth}"
if [[ $# -lt 3 ]]; then
    echo "Aufruf: $0 AUFGABE VARIANTE BEFEHL [ARGUMENT …]" >&2
    exit 2
fi
task=$1
variant=$2
shift 2
exec "$sp" messen --client codex --task "$task" --variant "$variant" --pfad "${DISKMOTH_OUTPUT:-$PWD}" --json -- "$@"
