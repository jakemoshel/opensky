"""The Mac build wrappers keep SwiftPM's native fallback scoped to ':' paths."""
import os
from pathlib import Path
import subprocess

import pytest


HELPER = Path(__file__).resolve().parents[1] / "app" / "scripts" / "swiftpm.sh"


@pytest.mark.parametrize(("folder", "args", "expected"), [
    ("plain with spaces", ["test", "--filter", "VoiceTests"], ["test", "--filter", "VoiceTests"]),
    ("parent : Swift project", ["test", "--filter", "VoiceTests"],
     ["test", "--build-system", "native", "--filter", "VoiceTests"]),
    ("parent : Swift project", ["build", "-c", "release", "--show-bin-path"],
     ["build", "--build-system", "native", "-c", "release", "--show-bin-path"]),
    ("parent : Swift project", ["test", "--build-system", "xcode"],
     ["test", "--build-system", "xcode"]),
    ("parent : Swift project", ["test", "--build-system=native"],
     ["test", "--build-system=native"]),
])
def test_swiftpm_passes_the_exact_path_specific_arguments(tmp_path, folder, args, expected):
    stub = tmp_path / "tool"
    stub.mkdir()
    swift = stub / "swift"
    swift.write_text("""#!/bin/sh\nprintf '%s\n' "$@"\n""")
    swift.chmod(0o755)
    project = tmp_path / folder
    project.mkdir()
    result = subprocess.run(
        [str(HELPER), *args], cwd=project,
        env={**os.environ, "PATH": str(stub) + os.pathsep + os.environ["PATH"]},
        check=True, capture_output=True, text=True,
    )
    assert result.stdout.splitlines() == expected
