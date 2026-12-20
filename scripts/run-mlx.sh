#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
models="$PWD/.local-models"
export HF_HUB_CACHE="$models/hub" HF_HUB_OFFLINE=1 PYTHONPATH=.local-models/opendive
for file in mlx-nano/bin/python mlx-king/bin/python nano-mlx/model.safetensors.index.json king-mlx/model.safetensors.index.json; do
  test -f "$models/$file" || { echo "Run scripts/setup-mlx.sh first." >&2; exit 1; }
done
for port in 8000 8001; do
  if nc -z 127.0.0.1 "$port" 2>/dev/null; then
    echo "Port $port is in use. Stop the existing decision server first." >&2
    exit 1
  fi
done
"$models/mlx-nano/bin/python" scripts/nano_mlx.py &
nano=$!
trap 'kill "$nano" ${king:+"$king"} 2>/dev/null || true; wait || true' EXIT
trap 'exit 130' INT TERM
"$models/mlx-king/bin/python" scripts/serve-kinglet.py --mlx \
  --timing-gate "$models/kinglet/runs/rc-v3-bienc-s13/best" &
king=$!
for i in {1..120}; do
  kill -0 "$nano" && kill -0 "$king" || exit 1
  if curl -fs --max-time 1 http://127.0.0.1:8000/health >/dev/null &&
     curl -fs --max-time 1 http://127.0.0.1:8001/health >/dev/null; then
    echo "Nano and Kinglet are ready. Keep this terminal open. Press Control-C to stop both."
    while kill -0 "$nano" && kill -0 "$king"; do sleep 2; done
    exit 1
  fi
  sleep 1
done
echo "Timed out waiting for both models." >&2
exit 1
