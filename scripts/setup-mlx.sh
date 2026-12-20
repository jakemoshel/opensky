#!/bin/sh
# Install the optional decision servers without changing user settings or login items.
set -eu
cd "$(dirname "$0")/.."
[ "$(uname -sm)" = "Darwin arm64" ] || { echo "MLX requires an Apple Silicon Mac." >&2; exit 1; }
command -v uv >/dev/null || { echo "Install uv first." >&2; exit 1; }
models="$PWD/.local-models"
export HF_HUB_CACHE="$models/hub"
dive="$models/opendive"
rev=e9e71e06c66e8935154cc4015626950b9ede0bd5
if [ ! -e "$dive" ]; then
  git clone https://github.com/sahilmahendrakar/opendive.git "$dive"
  git -C "$dive" checkout --detach "$rev"
fi
[ "$(git -C "$dive" rev-parse HEAD)" = "$rev" ] || {
  echo "Existing OpenDive checkout differs. Use a fresh OpenSkyDrive clone for this profile." >&2
  exit 1
}
uv venv --allow-existing --python 3.12 "$models/mlx-king"
uv venv --allow-existing --python 3.13 "$models/mlx-nano"
king="$models/mlx-king/bin/python"
uv pip install --python "$models/mlx-nano/bin/python" 'opendecider[serve]==0.9.0' 'mlx==0.33.0' 'tokenizers==0.23.3'
uv pip install --python "$king" -r "$dive/requirements.txt" 'mlx==0.33.0' 'torch==2.16.0' 'torchvision==0.29.2' 'transformers==5.27.1' 'peft==0.22.0' 'accelerate==1.16.0'
PYTHONPATH=.local-models/opendive "$king" scripts/fetch_mlx.py
echo "Ready. Start scripts/run-mlx.sh before opening OpenSkyDrive."
