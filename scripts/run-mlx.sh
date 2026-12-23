#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
models="$PWD/.local-models"
export HF_HUB_CACHE="$models/hub" HF_HUB_OFFLINE=1
test -x "$models/mlx-nano/bin/python" && test -f "$models/nano-mlx/model.safetensors.index.json" || {
  echo "Run scripts/setup-mlx.sh first." >&2
  exit 1
}
exec "$models/mlx-nano/bin/python" scripts/nano_mlx.py
