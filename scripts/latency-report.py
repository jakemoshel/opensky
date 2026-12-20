#!/usr/bin/env python3
"""Summarize timing metadata from one private OpenSkyDrive session, offline.

This intentionally does not use the transcript-oriented session report. No
filename, event ID, free-form label, model name, or request content is emitted.
"""
from __future__ import annotations

from collections import Counter
from dataclasses import dataclass, field
import json
from math import ceil
from pathlib import Path
from statistics import median
import sys
from typing import Any, TextIO


USAGE = "Usage: python3 scripts/latency-report.py SESSION.jsonl"
MAX_NUMBER = 10**12  # reject non-finite and implausibly large numeric inputs
MAX_LINE = 2 * 1024 * 1024
TIMING_FIELDS = (
    ("speech_ms", "Recorded audio (includes trailing silence)"),
    ("pause_ms", "Endpoint silence"),
    ("wait_ms", "Logged end-to-words-ready (includes transcription)"),
    ("stt_ms", "Final transcription"),
)
LOCATIONS = ("local", "cloud", "unclassified")
LIVE_MODES = ("drive", "background")
MODEL_PHASES = {
    "plan": "planning",
    "speech_preview": "planner preview",
    "speech_timing": "speech timing",
    "decision": "bounded decision",
    "screen_target": "vision target",
    "live_connect": "live connection",
}
OUTCOMES = ("ok", "fallback", "error", "cancelled")
LAUNCH_WAITS = (
    ("launch_display_wait", "Launch display handoff", ("ready", "timeout")),
    ("launch_view_wait", "Launch foreground + fresh capture", ("ready", "timeout", "invalidated", "cancelled")),
)
EARLY_GATES = ("explicit_wake", "held_shortcut")


def number(value: Any) -> int | float | None:
    return value if type(value) in (int, float) and 0 <= value <= MAX_NUMBER else None


def token(value: Any) -> str | None:
    return value if isinstance(value, str) and 1 <= len(value) <= 128 else None


def task_number(value: Any) -> int | None:
    return value if type(value) is int and 0 < value <= 2**63 - 1 else None


def elapsed(start: int | float | None, end: int | float | None) -> float | None:
    return (end - start) * 1000 if start is not None and end is not None and end >= start else None


def ms(value: int | float | None) -> str:
    return f"{value:.1f} ms" if value is not None else "unknown"


def summary(values: list[int | float]) -> str:
    if len(values) == 1:
        return ms(values[0]) + " (1 measured)"
    if values:
        count = len(values)
        details = f"{ms(median(values))} median, {ms(min(values))} to {ms(max(values))} ({count} measured)"
        # An upper percentile from a few reads mainly reports the single
        # slowest observation and is easy to overinterpret.
        if count >= 20:
            details += f", p95 {ms(sorted(values)[ceil(count * 0.95) - 1])}"
        return details
    return "unknown (no measurements)"


@dataclass
class Calls:
    outcomes: Counter = field(default_factory=Counter)
    phases: Counter = field(default_factory=Counter)
    durations: list[int | float] = field(default_factory=list)
    first_tokens: list[int | float] = field(default_factory=list)


@dataclass
class Report:
    header: bool = False
    skipped: int = 0
    speech: int = 0
    typed: int = 0
    speech_durations: dict[str, list[int | float]] = field(
        default_factory=lambda: {key: [] for key, _ in TIMING_FIELDS}
    )
    model_calls: dict[str, Calls] = field(default_factory=lambda: {key: Calls() for key in LOCATIONS})
    started_calls: dict[str, str] = field(default_factory=dict)
    starts_without_id: Counter = field(default_factory=Counter)
    ended_calls: set[str] = field(default_factory=set)
    sent_commands: dict[str, tuple[str, int | float | None] | None] = field(default_factory=dict)
    acknowledged: set[str] = field(default_factory=set)
    live_sends: int = 0
    live_acks: int = 0
    failed_live_acks: int = 0
    simulated_acks: int = 0
    first_ack: tuple[bool, float | None] | None = None
    ack_delays: list[float] = field(default_factory=list)
    starts: int = 0
    launch_waits: dict[tuple[str, str], list[int | float]] = field(default_factory=dict)
    stop_drains: list[int | float] = field(default_factory=list)
    early_gates: Counter = field(default_factory=Counter)
    tasks: dict[int, int | float | None] = field(default_factory=dict)
    terminals: Counter = field(default_factory=Counter)
    task_delays: dict[str, list[float]] = field(default_factory=lambda: {"done": [], "stopped": []})

    def ingest(self, record: dict[str, Any]) -> None:
        kind = record.get("type")
        t = number(record.get("t"))
        if kind == "session":
            if self.header:
                raise ValueError("multiple sessions")
            self.header = True
        elif kind == "heard":
            if record.get("typed") is True:
                self.typed += 1
            else:
                self.speech += 1
                timing = record.get("heard")
                if isinstance(timing, dict):
                    for key, _ in TIMING_FIELDS:
                        if (value := number(timing.get(key))) is not None:
                            self.speech_durations[key].append(value)
        elif kind in ("model_call_started", "model_call"):
            self.model(record, kind)
        elif kind == "send":
            mode = record.get("mode")
            cmd = token(record.get("cmd_id"))
            if isinstance(mode, str) and (mode in LIVE_MODES or mode == "dry-run") and cmd is not None:
                if cmd not in self.sent_commands:
                    self.live_sends += mode in LIVE_MODES
                    self.sent_commands[cmd] = (mode, t)
                else:
                    # Command IDs are unique within the session. Do not pair a reused ID.
                    self.sent_commands[cmd] = None
        elif kind == "result":
            self.ack(record, t)
        elif kind == "stop_barrier_drained":
            if (duration := number(record.get("ms"))) is not None:
                self.stop_drains.append(duration)
        elif kind == "speech_gate_action":
            gate = record.get("timing_model")
            if gate in EARLY_GATES:
                self.early_gates[gate] += 1
        elif any(kind == event for event, _, _ in LAUNCH_WAITS):
            allowed = next(outcomes for event, _, outcomes in LAUNCH_WAITS if event == kind)
            outcome = record.get("outcome")
            if outcome in allowed and (duration := number(record.get("ms"))) is not None:
                self.launch_waits.setdefault((kind, outcome), []).append(duration)
        elif kind == "task_start":
            if (task := task_number(record.get("task_id"))) is not None:
                self.starts += 1
                self.tasks[task] = t if task not in self.tasks else None
        elif kind == "task":
            task, state = task_number(record.get("task_id")), record.get("state")
            if task in self.tasks and state in ("done", "stopped"):
                self.terminals[state] += 1
                if (duration := elapsed(self.tasks.pop(task), t)) is not None:
                    self.task_delays[state].append(duration)

    def model(self, record: dict[str, Any], kind: str) -> None:
        op = record.get("operation")
        if op == "final_transcript":
            return  # the same STT is already measured in heard.heard.stt_ms
        location = record.get("location")
        if location not in LOCATIONS[:2]:
            location = "unclassified"
        call = token(record.get("call_id"))
        if kind == "model_call_started":
            if call is None:
                self.starts_without_id[location] += 1
            elif call not in self.ended_calls:
                self.started_calls.setdefault(call, location)
            return
        if call is not None:
            if call in self.ended_calls:
                return
            self.ended_calls.add(call)
            self.started_calls.pop(call, None)
        data = self.model_calls[location]
        outcome = record.get("outcome")
        if outcome == "canceled":
            outcome = "cancelled"
        data.outcomes[outcome if outcome in OUTCOMES else "unknown"] += 1
        phase = MODEL_PHASES.get(op, "other") if isinstance(op, str) else "other"
        data.phases[phase] += 1
        duration = number(record.get("ms"))
        if duration is not None:
            data.durations.append(duration)
        first = number(record.get("ttft_ms"))
        if first is not None and (duration is None or first <= duration):
            data.first_tokens.append(first)

    def ack(self, record: dict[str, Any], t: int | float | None) -> None:
        cmd = token(record.get("cmd_id"))
        ok = record.get("ok")
        # This exact string is written by the brain for a timeout, not the Mac.
        if cmd is None or cmd in self.acknowledged or type(ok) is not bool or record.get("error") == "no acknowledgement":
            return
        paired = self.sent_commands.get(cmd)
        if paired is None:
            return
        mode, sent = paired
        self.acknowledged.add(cmd)
        if mode == "dry-run":
            self.simulated_acks += 1
            return
        self.live_acks += 1
        self.failed_live_acks += not ok
        duration = elapsed(sent, t)
        if self.first_ack is None:
            self.first_ack = ok, duration
        if duration is not None:
            self.ack_delays.append(duration)

    def render(self) -> str:
        trace_note = (
            "No session header; this may be a partial trace."
            if not self.header else "Session header present; logs can still be partial or muted."
        )
        lines = ["OpenSkyDrive latency report (timing metadata only)", trace_note]
        if self.skipped:
            lines.append(f"Skipped {self.skipped} unreadable or oversized records.")
        lines += ["", "Speech endpoint (Mac-measured durations)",
                  f"  {self.speech} spoken finals; {self.typed} typed requests."]
        for key, label in TIMING_FIELDS:
            values = self.speech_durations[key]
            missing = self.speech - len(values)
            lines.append(f"  {label}: {summary(values)}" + (f"; {missing} not recorded" if missing else ""))
        lines += ["  These durations overlap; don't add them. Missing silence can mean Hold to Talk.",
                  "", "Action-model calls (session-wide, excludes final transcription)"]
        pending = Counter(self.started_calls.values()) + self.starts_without_id
        if not any(data.outcomes for data in self.model_calls.values()) and not pending:
            lines.append("  No action-model calls recorded; this does not prove that no model ran.")
        for location, data in self.model_calls.items():
            if not data.outcomes and not pending[location]:
                continue
            n = sum(data.outcomes.values())
            outcomes = ", ".join(f"{data.outcomes[key]} {key}" for key in (*OUTCOMES, "unknown") if data.outcomes[key])
            phases = ", ".join(f"{count} {phase}" for phase, count in sorted(data.phases.items()))
            lines.append(f"  {location.capitalize()}: {n} finished" + (f" ({outcomes})" if outcomes else "")
                         + f"; {pending[location]} started without a finish.")
            if n:
                lines.append(f"    Recorded call duration: {summary(data.durations)}; phases: {phases}.")
                if data.first_tokens:
                    lines.append(f"    Time to first model token: {summary(data.first_tokens)}.")
        lines += ["", "Command acknowledgements (server clock)"]
        if self.first_ack is None:
            lines.append("  First live command ACK: unknown (no matched live ACK).")
        else:
            ok, delay = self.first_ack
            result = "success" if ok else "failure"
            timing = f"{ms(delay)} from dispatch log" if delay is not None else "timing unknown"
            lines.append(f"  First live command ACK: {timing} ({result}).")
        lines += [
            f"  Matched live ACKs: {self.live_acks} ({self.failed_live_acks} failed); "
            f"{self.live_sends - self.live_acks} live sends without a matched ACK; {self.simulated_acks} dry-run ACKs.",
            f"  Live dispatch-to-ACK: {summary(self.ack_delays)}.",
            "  An ACK is the reply received by the server, not proof of an OS action or a visible result.",
            "", "Voice and launch handoffs (server clock)",
            f"  Exact early shortcut candidates: {self.early_gates['explicit_wake']} wake-addressed, "
            f"{self.early_gates['held_shortcut']} held; candidates still pass the safety gate.",
            f"  Stop barrier drain before sending ACK: {summary(self.stop_drains)}.",
        ]
        for event, label, outcomes in LAUNCH_WAITS:
            pairs = [(outcome, self.launch_waits[(event, outcome)])
                     for outcome in outcomes if (event, outcome) in self.launch_waits]
            lines.append(f"  {label}: " + ("; ".join(f"{o} {summary(v)}" for o, v in pairs) or "unknown"))
        lines += [
            "  These samples do not measure microphone-to-Stop or the app's actual repaint.",
            "", "Task status (server clock, same task ID only)",
        ]
        for state in ("done", "stopped"):
            lines.append(f"  {state.capitalize()}: {self.terminals[state]} paired; from task start "
                         f"{summary(self.task_delays[state])}.")
        lines += [
            f"  {self.starts - sum(self.terminals.values())} task starts without a paired terminal status.",
            "", "Not measurable here: last word to first OS action or final command to Done.",
            "There is no common request ID across voice, model, command, and task records. Mac durations and server timestamps cannot be joined.",
            "Use Model Logs for model calls grouped by task when the brain recorded a request number.",
        ]
        return "\n".join(lines)


def read(stream: TextIO) -> Report:
    report = Report()
    saw_record = False
    while text := stream.readline(MAX_LINE + 1):
        if len(text) > MAX_LINE:
            report.skipped += 1
            while text and not text.endswith("\n"):
                text = stream.readline(MAX_LINE + 1)
            continue
        if not text.strip():
            continue
        try:
            record = json.loads(text)
        except (ValueError, RecursionError):
            report.skipped += 1
            continue
        if not isinstance(record, dict):
            report.skipped += 1
            continue
        if saw_record and record.get("type") == "session":
            raise ValueError("session header is not first")
        report.ingest(record)
        saw_record = True
    return report


def main(args: list[str] | None = None) -> int:
    args = sys.argv[1:] if args is None else args
    if args in (["-h"], ["--help"]):
        print(USAGE + "\nSummarize one local session log without displaying its private contents.")
        return 0
    if len(args) != 1:
        print(USAGE, file=sys.stderr)
        return 2
    try:
        with Path(args[0]).open(encoding="utf-8", errors="replace") as stream:
            report = read(stream)
    except (OSError, ValueError):
        print("Unable to read one session log. Select a readable JSONL file from a single session.", file=sys.stderr)
        return 1
    print(report.render())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
