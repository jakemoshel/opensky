#!/bin/sh
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
models="$root/.local-models"
export HF_HUB_CACHE="$models/hub"
cd "$root"
export PYTHONPATH=".local-models/opendive${PYTHONPATH:+:$PYTHONPATH}"
exec "$models/opendive/.venv/bin/python" "$root/scripts/serve-kinglet.py" \
  --adapter "$models/kinglet/results/v3-train/v3a/run/best" \
  --timing-gate "$models/kinglet/runs/rc-v3-bienc-s13/best"
