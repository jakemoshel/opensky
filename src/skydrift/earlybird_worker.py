"""Stream PCM through a locally installed Earlybird model over process pipes."""
from __future__ import annotations

import base64
import json
import sys
from pathlib import Path


def main() -> None:
    model_dir = Path(sys.argv[1]).resolve(strict=True)
    sys.path.insert(0, str(model_dir))

    import numpy as np
    from earlybird import Earlybird

    model = Earlybird.from_pretrained(str(model_dir))
    print("{}", flush=True)

    utterance = None
    stream = None
    for line in sys.stdin:
        request = json.loads(line)
        if request["utterance"] != utterance:
            utterance = request["utterance"]
            stream = model.stream(guess=0)
        audio = base64.b64decode(request["samples"], validate=True)
        stream.feed(np.frombuffer(audio, dtype="<f4"))
        if request["final"]:
            update = stream.finish()
            utterance = None
        else:
            update = stream.update()
        print(json.dumps({
            "text": update.text,
            "confidence": min((p for _, p in update.words), default=0.0),
        }), flush=True)


if __name__ == "__main__":
    main()
