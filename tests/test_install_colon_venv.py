"""Exercise the installer without macOS, package downloads or a real home."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

import pytest


INSTALLER = Path(__file__).resolve().parents[1] / "scripts" / "install.sh"


@pytest.fixture
def sandbox(tmp_path):
    home = tmp_path / "home"
    home.mkdir()
    support = home / "Library" / "Application Support" / "Skydrift"
    tools = tmp_path / "bin"
    tools.mkdir()

    def tool(name, body):
        path = tools / name
        path.write_text("#!/bin/sh\nset -eu\n" + body)
        path.chmod(0o700)

    tool("uname", "echo Darwin\n")
    tool("sw_vers", "echo 14.9\n")
    tool("uv", """
case "$1" in
  venv)
    for target do :; done
    case "$target" in *:*) exit 71 ;; esac
    mkdir -p "$target/bin"
    ln -s "$FAKE_PYTHON" "$target/bin/python"
    printf '%s\n' "$target" >> "$VENV_CREATED"
    ;;
  pip)
    [ "$2" = install ]
    [ "$5" = --python ] || [ "$4" = --python ]
    ;;
  *) exit 72 ;;
esac
""")
    tool("python-for-uv", """
if [ "$1" = -m ] && [ "$2" = skydrift.cli ] && [ "$3" = --version ]; then
  exit 0
fi
exec "$REAL_PYTHON" "$@"
""")
    count = tmp_path / "venvs"
    env = dict(os.environ, HOME=str(home), PATH=f"{tools}:{os.environ['PATH']}",
               SDKROOT="test", REAL_PYTHON=sys.executable, FAKE_PYTHON=str(tools / "python-for-uv"),
               VENV_CREATED=str(count))

    def install(name):
        root = tmp_path / name
        entry = root / "scripts" / "install.sh"
        entry.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(INSTALLER, entry)
        result = subprocess.run(["sh", str(entry), "--brain"], env=env,
                                capture_output=True, text=True, check=False)
        return root.resolve(), result

    def managed(root):
        key = hashlib.sha256(os.fsencode(root)).hexdigest()
        return support / "checkout-venvs" / key / "venv"

    return tmp_path, support, count, install, managed


def test_colon_checkout_uses_private_venv_and_reuses_existing_alias(sandbox):
    _, support, count, install, managed = sandbox
    name = "open source MCP : apps"
    root, result = install(name)
    assert result.returncode == 0, result.stderr
    venv = managed(root)
    assert (root / ".venv").readlink() == venv
    assert os.access(root / ".venv/bin/python", os.X_OK)
    assert venv.parent.stat().st_mode & 0o077 == 0
    assert json.loads((support / "brain.json").read_text()) == {
        "python": str(venv / "bin/python"), "root": str(root),
    }
    _, again = install(name)
    assert again.returncode == 0, again.stderr
    assert count.read_text().splitlines() == [str(venv)]
    other, different = install("another : checkout")
    assert different.returncode == 0, different.stderr
    assert (other / ".venv").readlink() == managed(other) != venv


def test_normal_checkout_keeps_in_tree_venv(sandbox):
    _, support, _, install, _ = sandbox
    root, result = install("normal checkout")
    assert result.returncode == 0, result.stderr
    assert not (root / ".venv").is_symlink()
    assert json.loads((support / "brain.json").read_text())["python"] == str(root / ".venv/bin/python")
    assert not (support / "checkout-venvs").exists()


@pytest.mark.parametrize("symlink", [False, True])
def test_colon_checkout_preserves_unmanaged_venv(sandbox, symlink):
    tmp_path, support, count, install, _ = sandbox
    name = "checkout : existing environment"
    alias = tmp_path / name / ".venv"
    alias.parent.mkdir()
    if symlink:
        alias.symlink_to(tmp_path / "dangling")
    else:
        alias.mkdir()
        (alias / "keep").touch()
    _, result = install(name)
    assert result.returncode != 0
    assert "untouched" in result.stderr
    assert alias.is_symlink() if symlink else (alias / "keep").exists()
    assert not count.exists()
    assert not (support / "brain.json").exists()


def test_colon_checkout_preserves_unmanaged_external_slot(sandbox):
    tmp_path, _, count, install, managed = sandbox
    name = "checkout : unrelated data"
    venv = managed(tmp_path / name)
    venv.mkdir(parents=True)
    (venv / "important").touch()
    _, result = install(name)
    assert result.returncode != 0
    assert "not an OpenSkyDrive checkout environment" in result.stderr
    assert (venv / "important").exists()
    assert not count.exists()
