"""Serve the OpenDive speech timing gate over loopback."""

import argparse
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
import re
from threading import Lock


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
            self.reply(200, {"status": "ok", "model": "opendive-23m", "timing": True})
        else:
            self.reply(404, {"error": "unknown endpoint"})

    def do_POST(self):
        if self.path != "/v1/timing":
            return self.reply(404, {"error": "unknown endpoint"})
        if self.headers.get("Origin") or self.headers.get_content_type() != "application/json":
            return self.reply(415, {"error": "expected a local JSON client"})
        self.connection.settimeout(5)
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 16 * 1024:
                raise ValueError("invalid request size")
            request = json.loads(self.rfile.read(size))
            with self.server.timing_lock:
                ready = self.server.timing(request)
        except (ValueError, KeyError, TypeError, AttributeError, OSError):
            return self.reply(400, {"error": "invalid timing request"})
        self.reply(200, {"ready": ready})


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
    parser.add_argument("--timing-gate", required=True)
    parser.add_argument("--navigation-gate")
    parser.add_argument("--navigation-threshold", type=float)
    args = parser.parse_args()
    threshold = args.navigation_threshold
    if bool(args.navigation_gate) != (threshold is not None) or (threshold is not None and not math.isfinite(threshold)):
        parser.error("navigation timing requires a checkpoint and finite threshold")
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ.setdefault("FASTCU_QUERY", "heard")
    with ThreadingHTTPServer(("127.0.0.1", args.port), Handler) as server:
        server.timing_lock = Lock()
        server.timing = timing_model(args.timing_gate, args.navigation_gate, threshold)
        server.serve_forever()


if __name__ == "__main__":
    main()
