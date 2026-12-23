"""Download and verify the pinned MLX Nano model."""
from hashlib import file_digest
from pathlib import Path

from huggingface_hub import snapshot_download


def checksum(path):
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


if __name__ == "__main__":
    folder = Path(".local-models/nano-mlx")
    snapshot_download("jakemoshel/opendecider-nano-mlx-8bit",
                      revision="87719540f3e022f54d17110c37f64cfdc267b24e", local_dir=folder)
    manifest = folder / "SHA256SUMS"
    if checksum(manifest) != "e8c0c82cf959b0849383b9c2ad6bffbaa86d98dbd93d7d9443c7a8e17a4497f2":
        raise ValueError("Unexpected Nano manifest")
    for line in manifest.read_text().splitlines():
        expected, filename = line.split()
        if checksum(folder / filename) != expected:
            raise ValueError(f"Unexpected checksum for {filename}")
