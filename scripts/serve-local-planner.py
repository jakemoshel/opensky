#!/usr/bin/env python3
"""Serve the OpenSkyDiver text planner on loopback without executing commands."""

import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
from time import perf_counter

from skydrift.commands import Command, parse_line

from skydrift.workflow import WORKFLOW_VERBS, workflow_messages


class Planner:
    def __init__(self, checkpoint):
        from mlx_lm import load, stream_generate
        from mlx_lm.sample_utils import make_sampler

        self.generate = stream_generate
        self.model, self.tokenizer = load(str(checkpoint))
        self.sampler = make_sampler(0)

    def propose(self, request, state, confirmed, choices):
        prompt = self.tokenizer.apply_chat_template(
            workflow_messages(request, state, confirmed, choices),
            add_generation_prompt=True, enable_thinking=False,
        )
        start = perf_counter()
        text = ""
        for chunk in self.generate(
            self.model, self.tokenizer, prompt, sampler=self.sampler, max_tokens=4,
        ):
            text += chunk.text
            if "\n" in text.lstrip():
                break
        choice = text.strip()
        return {
            "choice": choice if len(choice) == 1 and 0 <= ord(choice) - ord("A") < len(choices) else None,
            "elapsed_ms": round((perf_counter() - start) * 1000, 2),
        }


def valid_choice(line):
    if not isinstance(line, str) or len(line) > 250 or "\n" in line:
        return False
    action = parse_line(line)
    return isinstance(action, Command) and action.verb in WORKFLOW_VERBS


class PlannerHandler(BaseHTTPRequestHandler):
    def reply(self, status, data):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path != "/health":
            return self.reply(404, {"error": "Unknown endpoint."})
        self.reply(200, {"status": "ok", "mode": "propose-only"})

    def do_POST(self):
        if self.path != "/v1/next-action":
            return self.reply(404, {"error": "Unknown endpoint."})
        if self.headers.get("Origin") or self.headers.get_content_type() != "application/json":
            return self.reply(415, {"error": "Expected a local JSON client."})
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 8192:
                raise ValueError
            self.connection.settimeout(5)
            body = json.loads(self.rfile.read(size))
            request, state = body["request"], body["state"]
            confirmed = body.get("confirmed", [])
            choices = body["choices"]
            if not (
                isinstance(request, str) and 0 < len(request.strip()) <= 800
                and isinstance(state, str) and 0 < len(state.strip()) <= 2500
                and isinstance(confirmed, list) and len(confirmed) <= 8
                and all(isinstance(line, str) and len(line) <= 250 and isinstance(parse_line(line), Command)
                        for line in confirmed)
                and isinstance(choices, list) and 2 <= len(choices) <= 8
                and all(valid_choice(line) for line in choices)
            ):
                raise ValueError
        except (TypeError, ValueError, KeyError, TimeoutError):
            return self.reply(400, {"error": "Expected request, state, choices, and optional confirmed command lines."})
        result = self.server.planner.propose(request, state, confirmed, choices)
        self.reply(200, result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--port", type=int, default=18045)
    args = parser.parse_args()
    if not (args.model / "config.json").is_file():
        parser.error("--model must point to a downloaded MLX model directory")
    with HTTPServer(("127.0.0.1", args.port), PlannerHandler) as server:
        server.planner = Planner(args.model)
        print(f"Local planner preview at http://127.0.0.1:{server.server_port}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
