"""Run Phonon Nano on local 16 kHz float32 PCM over the speech worker pipe."""

import base64
import json
import os
from pathlib import Path
import sys


def main() -> None:
    cache = Path(sys.argv[1]).resolve(strict=True)
    os.environ["FERMION_CACHE_DIR"] = str(cache / "weights")
    os.environ["HF_HOME"] = str(cache / "huggingface")
    os.environ["HF_HUB_OFFLINE"] = "1"

    import fermion
    import numpy as np

    engine = fermion.load_speech("phonon-nano")
    print("{}", flush=True)
    for line in sys.stdin:
        request = json.loads(line)
        pcm = base64.b64decode(request["samples"], validate=True)
        audio = np.frombuffer(pcm, dtype="<f4")
        text, _, _ = engine.transcribe_array(audio)
        print(json.dumps({"text": text}), flush=True)


if __name__ == "__main__":
    main()
