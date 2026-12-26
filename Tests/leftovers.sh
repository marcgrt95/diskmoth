#!/bin/bash
set -euo pipefail
binary="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
work=$(mktemp -d /private/tmp/diskmoth-leftovers.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
export DISKMOTH_HOME="$work/history" DISKMOTH_WURZEL="$work/root" DISKMOTH_RUHE=0
python3 -B "$(dirname "$0")/leftovers.py" "$binary"
