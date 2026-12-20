"""A decision model whose every question, answer and wait is written to the session log."""
from __future__ import annotations

import time
from typing import Callable

from ..telemetry import model_call

MAX_TEXT = 300


class LoggedDecider:
    """Behaves like `decider`; `log` is `Telemetry.event`-shaped."""

    def __init__(self, decider, log: Callable[..., None]):
        self._decider, self._log = decider, log

    def __getattr__(self, name):
        return getattr(self._decider, name)

    async def decide(self, questions, *, text="", **kw):
        t0 = time.perf_counter()
        asked = dict(questions=[q.name for q in questions], backend=getattr(self._decider, "name", ""), text=text[:MAX_TEXT])
        try:
            with model_call(self._log, self._decider, "decision", image_count=len(kw.get("images", ()))):
                answers = await self._decider.decide(questions, text=text, **kw)
        except BaseException as exc:  # a timeout arrives here as a cancellation
            why = "no answer in time, or not needed any more" if type(exc).__name__ == "CancelledError" else f"{type(exc).__name__}: {exc}"[:300]
            self._log("decision_error", ms=round((time.perf_counter() - t0) * 1000, 1), error=why, **asked)
            raise
        self._log(
            "decision",
            ms=round((time.perf_counter() - t0) * 1000, 1),
            answers=[{k: v for k, v in a.__dict__.items() if v is not None} for a in answers or []],
            **asked,
        )
        return answers
