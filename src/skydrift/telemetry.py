"""Local-only JSONL log of timings and events. Nothing ever leaves the machine.

One file per session under `runs/`. Each line is a JSON object with `t`
(session seconds), `type` and fields. Frames are not stored, only their
sizes and timestamps. Spoken and typed text is stored, so treat the files as
private: only their owner can read them.
"""
from __future__ import annotations

import asyncio
from contextlib import contextmanager
from contextvars import ContextVar
import json
import os
import time
import uuid
from pathlib import Path
from typing import Any

from .clock import SessionClock


# Child tasks inherit the request even when the next utterance has already begun.
request_number: ContextVar[int | None] = ContextVar("request_number", default=None)


@contextmanager
def model_call(log, model, operation: str, *, base_url: str = "", image_count: int | None = None):
    """Record only call metadata in the local session log."""
    from .providers._http import is_loopback

    name = model if isinstance(model, str) else model.name
    endpoint = base_url or getattr(model, "base_url", "")
    local = name in {"local", "speech-transcriber"} or name.split(":")[0] == "fake" or is_loopback(endpoint)
    call = uuid.uuid4().hex[:12]
    fields = {"call_id": call, "model": name, "operation": operation, "location": "local" if local else "cloud"}
    if image_count is not None:
        fields["images"] = image_count
    start = time.perf_counter()
    log("model_call_started", **fields)
    outcome = "ok"
    try:
        yield
    except (asyncio.CancelledError, GeneratorExit):
        outcome = "cancelled"
        raise
    except Exception:
        outcome = "error"
        raise
    finally:
        reported = getattr(model, "reported_model", None)
        if local and isinstance(reported, str) and reported in ("kinglet-2b", "opendecider-nano"):
            fields["model"] = reported
        timing = getattr(model, "timing", None)
        usage = {}
        for key in ("input_tokens", "cached_input_tokens", "output_tokens"):
            if (value := getattr(timing, key, None)) is not None:
                usage[key] = value
        if token := getattr(timing, "first_token_at", None):
            usage["ttft_ms"] = round((token - timing.request_start) * 1000, 1)
        log("model_call", **fields, **usage, outcome=outcome, ms=round((time.perf_counter() - start) * 1000, 1))


class Telemetry:
    def __init__(self, runs_dir: str | Path, clock: SessionClock, session_id: str | None = None, enabled: bool = True,
                 keep: int | None = None):
        self.clock = clock
        self.session_id = session_id or time.strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:6]
        self.enabled = enabled
        self.path: Path | None = None
        self.muted = False  # set while a password may be in what is logged
        self.hidden: frozenset[str] = frozenset()  # words that are never written, even later
        self._fh = None
        if enabled:
            d = Path(runs_dir).expanduser()
            d.mkdir(mode=0o700, parents=True, exist_ok=True)
            if keep is not None:
                _remove_old(d, keep - 1)
            self.path = d / f"{self.session_id}.jsonl"
            self._fh = open(os.open(self.path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600), "a", encoding="utf-8")

    def event(self, type_: str, **fields: Any) -> None:
        if not self._fh or self.muted:
            return
        if type_ in {"model_call", "model_call_started", "local_action"} and request_number.get() is not None:
            fields["request_number"] = request_number.get()
        rec = {"t": round(self.clock.now(), 4), "type": type_, **fields}
        try:
            self._fh.write(self._without_hidden(json.dumps(rec, default=str)) + "\n")
            self._fh.flush()
        except OSError:
            self._fh = None  # a full disk ends the log, never the request

    def hide(self, *texts: str) -> None:
        self.hidden |= {json.dumps(t)[1:-1] for t in texts if t.strip()}

    def _without_hidden(self, line: str) -> str:
        for secret in self.hidden:
            line = line.replace(secret, "[hidden]")
        return line

    def close(self) -> None:
        if self._fh:
            self._fh.close()
            self._fh = None


def _remove_old(folder: Path, keep: int) -> None:
    """Delete all but the newest `keep` session logs."""
    logs = sorted(folder.glob("s_*.jsonl"), key=lambda p: p.stat().st_mtime_ns, reverse=True)
    for old in logs[max(0, keep):]:
        old.unlink(missing_ok=True)


def read_run(path: str | Path) -> list[dict[str, Any]]:
    out = []
    with Path(path).open(encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if line:
                out.append(json.loads(line))
    return out
