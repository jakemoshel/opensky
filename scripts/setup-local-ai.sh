#!/bin/sh
# Download the optional local voice, timing and vision models without bundling weights.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
command -v uv >/dev/null || { echo "Install uv first." >&2; exit 1; }
case "${1:-}" in
  ""|--voice-only) ;;
  *) echo "Usage: scripts/setup-local-ai.sh [--voice-only]" >&2; exit 2 ;;
esac
voice_models="$HOME/Library/Application Support/Skydrift/models"
if [ -L "$voice_models" ] && [ ! -e "$voice_models" ]; then
  rm "$voice_models"
fi
speech="$voice_models/fermion"
mkdir -p "$speech"
uv venv --allow-existing --python 3.12 "$speech/.venv"
uv pip install --python "$speech/.venv/bin/python" 'fermion-research==0.2.22'
FERMION_CACHE_DIR="$speech/weights" HF_HOME="$speech/huggingface" "$speech/.venv/bin/python" -c 'import fermion; fermion.load_speech("phonon-nano")'
cp "$root/src/skydrift/phonon_worker.py" "$speech/phonon_worker.py"
"$speech/.venv/bin/python" - "$voice_models" "$speech" <<'PY'
import json, sys
from pathlib import Path

models, speech = map(Path, sys.argv[1:])
manifest = models / "phonon-nano.json"
pending = manifest.with_suffix(".json.tmp")
pending.write_text(json.dumps({
    "python": str(speech / ".venv/bin/python"),
    "worker": str(speech / "phonon_worker.py"),
    "model": str(speech),
}, indent=2) + "\n")
pending.replace(manifest)
PY
if [ "${1:-}" = "--voice-only" ]; then
  echo "Phonon Nano ready."
  exit 0
fi

models="$root/.local-models"
export HF_HUB_CACHE="$models/hub"
dive="$models/opendive"
mkdir -p "$models"
if [ ! -d "$dive/.git" ]; then
  git clone https://github.com/sahilmahendrakar/opendive.git "$dive"
  git -C "$dive" checkout --detach e9e71e06c66e8935154cc4015626950b9ede0bd5
fi
uv venv --allow-existing --python 3.12 "$dive/.venv"
uv pip install --python "$dive/.venv/bin/python" -r "$dive/requirements.txt"
uv pip install --python "$dive/.venv/bin/python" -e "$dive"
"$dive/.venv/bin/python" - "$models/kinglet" <<'PY'
from pathlib import Path
import sys
from fastcu.live import weights
from fastcu.live.pairs import DEFAULT_PAIR, pair
from fastcu.models.d1_2b import D1TwoBPicker
from huggingface_hub import snapshot_download
from opendive.setup import small_backbone

root = Path(sys.argv[1])
for rel, digest in weights.files(DEFAULT_PAIR).items():
    path = root / rel
    if not path.is_file() or weights.sha256(str(path)) != digest:
        weights.hf_fetch(weights.KINGLET_REPO, rel, str(root))
    if weights.sha256(str(path)) != digest:
        raise SystemExit(f"Unexpected checksum for {rel}")
base = D1TwoBPicker()
snapshot_download(base.repo, revision=base.revision)
small = pair(DEFAULT_PAIR)["small_ckpt"]
repo, revision = small_backbone(str(root / small / "best/config.yaml"))
snapshot_download(repo, revision=revision)
PY
echo "Models ready. Run scripts/run-local-ai.sh in a separate terminal and set the loopback endpoints in docs/decision-models.md."
