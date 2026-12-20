"""Exercise optional MLX setup paths without downloading or invoking models."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

import pytest

SETUP = Path(__file__).resolve().parents[1] / "scripts" / "setup-mlx.sh"


@pytest.fixture
def install(tmp_path):
    home, tools = tmp_path / "home", tmp_path / "bin"
    home.mkdir()
    tools.mkdir()
    events = tmp_path / "uv.jsonl"

    def tool(name, content):
        path = tools / name
        path.write_text(content)
        path.chmod(0o700)
        return path

    tool("uname", "#!/bin/sh\nprintf '%s\\n' 'Darwin arm64'\n")
    tool("git", """#!/bin/sh
set -eu
[ "$1" = -C ] && [ "$3" = rev-parse ] && [ -d "$2" ]
printf '%s\n' e9e71e06c66e8935154cc4015626950b9ede0bd5
""")
    fetch = tool("fake-model-python", """#!/bin/sh
set -eu
[ "$1" = scripts/fetch_mlx.py ]
[ "$PYTHONPATH" = .local-models/opendive ]
""")
    tool("uv", '#!/bin/sh\nexec "$FIXTURE_PYTHON" "$UV_SCRIPT" "$@"\n')
    uv_script = tool("uv.py", """import json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ['UV_EVENTS'], 'a') as events:
    print(json.dumps(args), file=events)
if args[0] == 'venv':
    env = pathlib.Path(args[-1])
    assert ':' not in str(env)
    (env / 'bin').mkdir(parents=True, exist_ok=True)
    python = env / 'bin/python'
    if not python.exists():
        python.symlink_to(os.environ['MODEL_PYTHON'])
else:
    assert args[:2] == ['pip', 'install']
    assert ':' not in args[args.index('--python') + 1]
""")
    env = dict(os.environ, HOME=str(home), PATH=f"{tools}:{os.environ['PATH']}", UV_EVENTS=str(events),
               MODEL_PYTHON=str(fetch), FIXTURE_PYTHON=sys.executable, UV_SCRIPT=str(uv_script))

    def fixture(name, prepared=True):
        root = tmp_path / name
        root.mkdir()
        root = root.resolve()  # /var -> /private/var on macOS
        (root / "scripts").mkdir()
        shutil.copy(SETUP, root / "scripts/setup-mlx.sh")
        (root / ".local-models/opendive").mkdir(parents=True)
        digest = hashlib.sha256(os.fsencode(root)).hexdigest()
        slot = home / "Library/Application Support/Skydrift/checkout-venvs" / digest
        if prepared and ":" in name:
            (slot / "venv/bin").mkdir(parents=True)
            (slot / "venv/bin/python").symlink_to(sys.executable)
            (slot / ".openskydrive-checkout-venv").touch()
            (root / ".venv").symlink_to(slot / "venv")
        return root, slot

    def run(root):
        return subprocess.run(["sh", "scripts/setup-mlx.sh"], cwd=root, env=env, check=False,
                              capture_output=True, text=True)

    def calls():
        return [json.loads(line) for line in events.read_text().splitlines()] if events.exists() else []

    return fixture, run, calls


def test_mlx_setup_keeps_normal_checkout_environments_in_place(install):
    fixture, run, calls = install
    root, slot = fixture("normal checkout")
    result = run(root)
    assert result.returncode == 0, result.stderr
    for row, name in zip(calls()[:2], ("mlx-king", "mlx-nano")):
        env = root / ".local-models" / name
        assert row[-1] == str(env) and not env.is_symlink()
    assert not slot.exists()


def test_mlx_setup_colon_reuses_private_environments_and_leaves_weights(install):
    fixture, run, calls = install
    root, slot = fixture("local models : preview")
    models = root / ".local-models"
    (models / "king-mlx").mkdir()
    checkpoint = models / "king-mlx/existing-checkpoint"
    checkpoint.write_text("keep")
    for _ in range(2):
        result = run(root)
        assert result.returncode == 0, result.stderr
    for name in ("mlx-king", "mlx-nano"):
        assert (models / name).readlink() == slot / name
        assert (models / name / "bin/python").exists()
    assert checkpoint.read_text() == "keep"
    assert [row[-1] for row in calls() if row[0] == "venv"] == [
        str(slot / name) for name in ("mlx-king", "mlx-nano")
    ] * 2


@pytest.mark.parametrize("conflict", ["existing", "external", "missing-install"])
def test_mlx_setup_refuses_unmanaged_paths_before_running_uv(install, conflict):
    fixture, run, calls = install
    root, slot = fixture("local models : preview", prepared=conflict != "missing-install")
    if conflict == "existing":
        keep = root / ".local-models/mlx-king"
        keep.mkdir()
        (keep / "keep").touch()
    elif conflict == "external":
        other = root / "existing"
        other.mkdir()
        keep = slot / "mlx-king"
        keep.symlink_to(other)
    else:
        keep = root / ".local-models/opendive"
    result = run(root)
    assert result.returncode != 0
    assert "untouched" in result.stderr or "scripts/install.sh first" in result.stderr
    assert keep.exists() and not calls()
