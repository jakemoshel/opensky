#!/bin/sh
# Install the optional decision servers without changing user settings or login items.
set -eu
cd "$(dirname "$0")/.."
root="$(pwd -P)"
cd "$root"
[ "$(uname -sm)" = "Darwin arm64" ] || { echo "MLX requires an Apple Silicon Mac." >&2; exit 1; }
command -v uv >/dev/null || { echo "Install uv first." >&2; exit 1; }
models="$root/.local-models"
king_alias="$models/mlx-king"
nano_alias="$models/mlx-nano"
king_env="$king_alias"
nano_env="$nano_alias"
case "$root" in
  *:*)
    # uv won't create a Python environment in a PATH component containing a
    # colon. Reuse the private checkout slot created by scripts/install.sh.
    store="$HOME/Library/Application Support/Skydrift/checkout-venvs"
    checksum=$(printf '%s' "$root" | shasum -a 256)
    slot="$store/${checksum%% *}"
    marker="$slot/.openskydrive-checkout-venv"
    if [ -L "$store" ] || [ -L "$slot" ] || [ -L "$marker" ] || [ ! -f "$marker" ] ||
       [ ! -L "$root/.venv" ] || [ "$(readlink "$root/.venv")" != "$slot/venv" ] ||
       [ ! -x "$root/.venv/bin/python" ]; then
      echo "Run scripts/install.sh first to prepare this checkout's private Python environments." >&2
      exit 1
    fi
    king_env="$slot/mlx-king"
    nano_env="$slot/mlx-nano"
    check_alias() {
      if [ ! -L "$2" ]; then
        if [ -L "$1" ]; then
          [ "$(readlink "$1")" = "$2" ] && return 0
        elif [ ! -e "$1" ]; then
          return 0
        fi
      fi
      echo "Leaving the existing $1 or $2 untouched; move the conflicting environment aside before reinstalling." >&2
      exit 1
    }
    check_alias "$king_alias" "$king_env"
    check_alias "$nano_alias" "$nano_env"
    ;;
esac
export HF_HUB_CACHE="$models/hub"
dive="$models/opendive"
rev=e9e71e06c66e8935154cc4015626950b9ede0bd5
if [ ! -e "$dive" ]; then
  git clone https://github.com/sahilmahendrakar/opendive.git "$dive"
  git -C "$dive" checkout --detach "$rev"
fi
[ "$(git -C "$dive" rev-parse HEAD)" = "$rev" ] || {
  echo "Existing OpenDive checkout differs. Use a fresh OpenSkyDiver clone for this profile." >&2
  exit 1
}
uv venv --allow-existing --python 3.12 "$king_env"
uv venv --allow-existing --python 3.13 "$nano_env"
if [ "$king_env" != "$king_alias" ]; then
  # Do not move or overwrite any existing weights, files, or directories.
  "$root/.venv/bin/python" - "$king_env" "$king_alias" "$nano_env" "$nano_alias" <<'PYLINK'
import os
import sys
for target, alias in zip(sys.argv[1::2], sys.argv[2::2]):
    try:
        os.symlink(target, alias)
    except FileExistsError:
        if not os.path.islink(alias) or os.readlink(alias) != target:
            sys.exit(f"error: leaving the existing {alias} untouched")
PYLINK
fi
king="$king_env/bin/python"
uv pip install --python "$nano_env/bin/python" 'opendecider[serve]==0.9.0' 'mlx==0.33.0' 'tokenizers==0.23.3'
uv pip install --python "$king" -r "$dive/requirements.txt" 'mlx==0.33.0' 'torch==2.16.0' 'torchvision==0.29.2' 'transformers==5.27.1' 'peft==0.22.0' 'accelerate==1.16.0'
PYTHONPATH=.local-models/opendive "$king" scripts/fetch_mlx.py
echo "Ready. Start scripts/run-mlx.sh before opening OpenSkyDiver."
