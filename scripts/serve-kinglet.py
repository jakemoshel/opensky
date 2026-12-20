"""Serve the cached Kinglet 2B vision decider through Skydrift's System One API."""

import argparse
from pathlib import Path
import base64
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
import json
import math
import os
import re
from threading import Event, Lock, Thread

from PIL import Image


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body):
        payload = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        if self.path == "/health":
            if self.server.ready.is_set():
                self.reply(200, {"status": "ok", "model": "kinglet-2b", "timing": self.server.timing is not None})
            else:
                self.reply(503, {"status": "loading", "model": "kinglet-2b"})
        else:
            self.reply(404, {"error": "unknown endpoint"})

    def do_POST(self):
        if self.path not in ("/v1/systemone", "/v1/timing"):
            return self.reply(404, {"error": "unknown endpoint"})
        if not self.server.ready.is_set():
            return self.reply(503, {"status": "loading"})
        if self.headers.get("Origin") or self.headers.get_content_type() != "application/json":
            return self.reply(415, {"error": "expected a local JSON client"})
        self.connection.settimeout(5)
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 8 * 1024 * 1024:
                raise ValueError("invalid request size")
            request = json.loads(self.rfile.read(size))
            if self.path == "/v1/timing":
                if self.server.timing is None:
                    return self.reply(503, {"error": "timing model is unavailable"})
                with self.server.timing_lock:
                    ready = self.server.timing(request)
                return self.reply(200, {"ready": ready})
            images = [decode_image(url) for url in request.get("images", [])]
            with self.server.vision_lock:
                result = self.server.model.system_one(request["state"], request["questions"], images)
        except (ValueError, KeyError, TypeError, AttributeError, OSError, Image.DecompressionBombError):
            return self.reply(400, {"error": "invalid System One request"})
        self.reply(200, {**result, "model": "kinglet-2b"})


def decode_image(url):
    prefix, encoded = url.split(",", 1)
    if prefix != "data:image/jpeg;base64":
        raise ValueError("expected a JPEG data URL")
    with Image.open(BytesIO(base64.b64decode(encoded, validate=True)), formats=["JPEG"]) as image:
        if image.width * image.height > 16_000_000:
            raise ValueError("image too large")
        return image.convert("RGB")


def timing_model(checkpoint, navigation_checkpoint=None, navigation_threshold=None):
    from fastcu.live.brain import BiencWhen
    from fastcu.live.policy_whenbig import load_settings
    from fastcu.schema import Candidate, Context
    from fastcu.whenbig import gate_pass

    model = BiencWhen(checkpoint, device="cpu", k=16).load()
    threshold = load_settings().theta
    navigation = BiencWhen(navigation_checkpoint, device="cpu", k=16).load() if navigation_checkpoint else None

    def score(request):
        text = request["text"]
        labels = request["candidates"]
        if not isinstance(text, str) or not 0 < len(text) <= 500 or not isinstance(labels, list) or not 0 < len(labels) <= 16:
            raise ValueError("invalid timing request")
        if any(not isinstance(label, str) or not 0 < len(label) <= 100 for label in labels):
            raise ValueError("invalid candidate")
        app = str(request.get("app", ""))[:100]
        context_id = sha256(json.dumps([app, labels]).encode()).hexdigest()
        ctx = Context(context_id, app, candidates=[
            Candidate(f"el:{i}", "element", label, app=app, tier="look")
            for i, label in enumerate(labels)
        ])
        if navigation and re.match(r"^(?:please\s+)?(?:open|go\s+to)\b", text.strip(), re.I):
            return gate_pass(navigation.score(ctx, text), navigation_threshold)
        return gate_pass(model.score(ctx, text), threshold)

    score({"text": "circle the search button", "candidates": ["Search button"]})
    return score


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8001)
    parser.add_argument("--adapter", help="Path to an OpenDive Kinglet adapter")
    parser.add_argument("--timing-gate", help="Path to the OpenDive 23M timing checkpoint")
    parser.add_argument("--mlx", action="store_true", help="Use 4-bit MLX decoder layers")
    parser.add_argument("--navigation-gate", help="Optional candidate used for navigation timing")
    parser.add_argument("--navigation-threshold", type=float, help="Calibrated navigation wait margin")
    args = parser.parse_args()
    if args.navigation_gate or args.navigation_threshold is not None:
        if not args.timing_gate or not args.navigation_gate or args.navigation_threshold is None:
            parser.error("navigation timing requires --timing-gate, --navigation-gate and --navigation-threshold")
        if not math.isfinite(args.navigation_threshold):
            parser.error("--navigation-threshold must be finite")
    # Keep large Metal tensors out of PyTorch's default 1 GiB heaps.
    os.environ.setdefault("PYTORCH_ALLOC_CONF", "mps_large_alloc_threshold_mb:10")
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ.setdefault("FASTCU_QUERY", "heard")
    with ThreadingHTTPServer(("127.0.0.1", args.port), Handler) as server:
        server.ready = Event()
        server.timing_lock = Lock()
        server.vision_lock = Lock()
        listener = Thread(target=server.serve_forever, daemon=True)
        listener.start()
        try:
            from fastcu.models.d1_2b import D1TwoBPicker
            from fastcu.posttrain.model import load_posttrained_picker

            picker = (load_posttrained_picker("d1-2b", args.adapter, device="mps")
                      if args.adapter else D1TwoBPicker(device="mps"))
            picker.load_on_device = True
            picker.load()
            if args.mlx or (Path(__file__).resolve().parents[1] / ".local-models/use-mlx").is_file():
                import gc
                import torch
                from king_mlx import convert
                convert(picker.model, 4)
                gc.collect()
                torch.mps.empty_cache()
            server.model = picker.model
            server.timing = (
                timing_model(args.timing_gate, args.navigation_gate, args.navigation_threshold)
                if args.timing_gate else None
            )
            # Warm the vision path before advertising readiness.
            server.model.system_one("Warmup", {"ready": {"type": "noul", "instructions": "Is this an image?"}},
                                    [Image.new("RGB", (320, 240))])
            server.ready.set()
            print(f"Kinglet 2B ready at http://127.0.0.1:{server.server_port}?images=1", flush=True)
            listener.join()
        finally:
            server.shutdown()


if __name__ == "__main__":
    main()
