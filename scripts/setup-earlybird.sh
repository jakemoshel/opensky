#!/bin/sh
# Connect a local Earlybird checkout to Skydrift without touching the brain environment.
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
if [ "$#" -ne 1 ] || [ ! -f "$1/release/earlybird/earlybird.safetensors" ]; then
  echo "Usage: $0 /path/to/earlybird (with release/earlybird model files)" >&2
  exit 2
fi
model="$(cd "$1/release/earlybird" && pwd -P)"
support="$HOME/Library/Application Support/Skydrift/models"
manifest="$support/earlybird.json"
if [ -e "$manifest" ]; then
  echo "Earlybird is already configured at $manifest"
  exit 0
fi
runtime="$HOME/.skydrift/earlybird-venv"
if [ ! -x "$runtime/bin/python" ]; then
  uv venv --python 3.12 "$runtime"
fi
uv pip install --python "$runtime/bin/python" 'torch==2.16.0' 'transformers==5.27.1'
worker="$root/src/skydrift/earlybird_worker.py"
ready="$(HF_HUB_OFFLINE=1 "$runtime/bin/python" -I -u "$worker" "$model" </dev/null)"
[ "$ready" = '{}' ] || exit 1
mkdir -p "$support"
"$runtime/bin/python" - "$manifest" "$runtime/bin/python" "$worker" "$model" <<'PYTHON'
import json
import sys

manifest, python, worker, model = sys.argv[1:]
with open(manifest, "x") as file:
    json.dump(dict(python=python, worker=worker, model=model), file, indent=2)
PYTHON
echo "Earlybird configured. Reopen Skydrift to use it with the English speech model."
