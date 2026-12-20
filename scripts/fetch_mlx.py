"""Download pinned model snapshots for the two local decision servers."""
from pathlib import Path

from fastcu.live import weights
from huggingface_hub import snapshot_download

ROOT = Path(".local-models")
KINGLET = "e372a5465c8f4fe39a48f9029d8c78930e30c6b9"


def fetch():
    for name, repo, revision, digest in (
        ("nano", "jakemoshel/opendecider-nano-mlx-8bit", "87719540f3e022f54d17110c37f64cfdc267b24e",
         "e8c0c82cf959b0849383b9c2ad6bffbaa86d98dbd93d7d9443c7a8e17a4497f2"),
        ("king", "jakemoshel/kinglet-2b-mlx-4bit", "6f1ebff32c91fe0b4c343d131c0f311406561160",
         "104d27c8a6209118de1a96fc376110aea14327d7f9c06f80c56dbdb4124b35fa"),
    ):
        folder = ROOT / f"{name}-mlx"
        snapshot_download(repo, revision=revision, local_dir=folder)
        manifest = folder / "SHA256SUMS"
        if weights.sha256(str(manifest)) != digest:
            raise ValueError(f"Unexpected manifest for {name}")
        for line in manifest.read_text().splitlines():
            expected, filename = line.split()
            if weights.sha256(str(folder / filename)) != expected:
                raise ValueError(f"Unexpected checksum for {name}/{filename}")
    for rel, digest in weights.files("v3a").items():
        if not rel.startswith("runs/rc-v3-bienc-s13/best/"):
            continue
        folder = ROOT / "kinglet"
        path = folder / rel
        if not path.is_file() or weights.sha256(str(path)) != digest:
            weights.hf_fetch(weights.KINGLET_REPO, rel, str(folder), revision=KINGLET)
        if weights.sha256(str(path)) != digest:
            raise ValueError(f"Unexpected checksum for {rel}")
    snapshot_download("LiquidAI/d1-2B", revision="8d1a2371d74692795ed438fef5c425f2978c80f0")
    snapshot_download("sentence-transformers/all-MiniLM-L6-v2", revision="1110a243fdf4706b3f48f1d95db1a4f5529b4d41")


if __name__ == "__main__":
    fetch()
