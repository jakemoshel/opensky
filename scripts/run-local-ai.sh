#!/bin/sh
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
models="$root/.local-models"
export HF_HUB_CACHE="$models/hub"
cd "$root"
export PYTHONPATH=".local-models/opendive${PYTHONPATH:+:$PYTHONPATH}"
exec "$models/opendive/.venv/bin/python" "$root/scripts/serve-timing.py" \
  --timing-gate "$models/timing/runs/rc-v3-bienc-s13/best"
