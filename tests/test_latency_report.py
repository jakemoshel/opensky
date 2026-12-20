"""Exercise the offline CLI with synthetic session logs, not user data."""
import json
from pathlib import Path
import subprocess
import sys


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "latency-report.py"


def run(path):
    return subprocess.run([sys.executable, str(SCRIPT), str(path)], capture_output=True, text=True, check=False)


def report(tmp_path, records, *, tail=""):
    path = tmp_path / "s_private-filename.jsonl"
    path.write_text("".join(json.dumps(row) + "\n" for row in records) + tail, encoding="utf-8")
    return run(path)


def test_tracks_each_clock_without_exposing_values_from_private_fields(tmp_path):
    data = report(tmp_path, [
        {"type": "session", "at": 1800000000, "provider": "secret-provider", "decider": "secret-decider"},
        {"type": "model_call", "operation": "final_transcript", "location": "local", "outcome": "ok", "ms": 140},
        {"type": "heard", "t": 3, "text": "secret-transcript", "app": "secret-app",
         "heard": {"speech_ms": 1050, "pause_ms": 300, "wait_ms": 180, "stt_ms": 140}},
        {"type": "model_call_started", "t": 3.03, "call_id": "secret-call", "location": "local",
         "operation": "screen_target", "model": "secret-model", "image": "secret-screenshot"},
        {"type": "model_call", "t": 3.1, "call_id": "secret-call", "location": "local",
         "operation": "screen_target", "model": "secret-model", "outcome": "fallback", "ms": 70,
         "reason": "secret-reason"},
        {"type": "model_call", "t": 3.3, "location": "cloud", "operation": "plan", "outcome": "ok", "ms": 190,
         "key": "secret-key", "url": "https://secret-url.example"},
        {"type": "task_start", "t": 3.4, "task_id": 23, "title": "secret-title"},
        {"type": "send", "t": 3.6, "cmd_id": "secret-command-id", "mode": "drive", "line": "secret-command"},
        {"type": "result", "t": 3.65, "cmd_id": "secret-command-id", "ok": True,
         "at": 888888, "observed": {"text": "secret-observed"}},
        {"type": "task", "task_id": 23, "t": 3.9, "state": "done", "title": "secret-title"},
    ])
    assert data.returncode == 0
    out = data.stdout
    assert "secret-" not in out and "private-filename" not in out and "1800000000" not in out and "888888" not in out
    assert "Endpoint silence: 300.0 ms" in out
    assert "end-to-words-ready (includes transcription): 180.0 ms" in out
    assert "Final transcription: 140.0 ms" in out
    assert "Local: 1 finished (1 fallback); 0 started without a finish." in out
    assert "Cloud: 1 finished (1 ok); 0 started without a finish." in out
    assert "First live command ACK: 50.0 ms from dispatch log (success)." in out
    assert "Done: 1 paired; from task start 500.0 ms" in out
    assert "not proof of an OS action or a visible result" in out
    assert "no common request ID" in out and "Mac durations and server timestamps cannot be joined." in out


def test_missing_final_clock_is_not_fabricated_and_partial_logs_can_be_read(tmp_path):
    data = report(tmp_path, [
        {"type": "heard", "heard": {"speech_ms": False, "pause_ms": -1, "stt_ms": 35}},
        {"type": "heard", "typed": True},
        {"type": "model_call_started", "location": "local", "call_id": "truncated-model"},
        {"type": "send", "mode": "drive", "cmd_id": "c0", "t": 4.0},
        {"type": "result", "cmd_id": "c0", "t": 3.8, "ok": False},
        {"type": "task_start", "task_id": 6, "t": 4.2},
        {"type": "task_stopped", "task_id": 6, "t": 4.4},  # abort requested, not terminal UI status
    ], tail='{"type": "broken", "private-transcript":')
    assert data.returncode == 0
    out = data.stdout
    assert "No session header; this may be a partial trace." in out
    assert "Skipped 1 unreadable or oversized records." in out and "private-transcript" not in out
    assert "1 spoken finals; 1 typed requests." in out
    assert "Endpoint silence: unknown" in out and "end-to-words-ready (includes transcription): unknown" in out
    assert "Local: 0 finished; 1 started without a finish." in out
    assert "First live command ACK: timing unknown (failure)." in out
    assert "1 task starts without a paired terminal status." in out


def test_timeouts_dry_run_and_repeated_acks_do_not_inflate_live_counts(tmp_path):
    data = report(tmp_path, [
        {"type": "session"},
        {"type": "send", "t": 0.1, "cmd_id": "a", "mode": "dry-run"},
        {"type": "result", "t": 0.2, "cmd_id": "a", "ok": True},
        {"type": "send", "t": 1, "cmd_id": "b", "mode": "drive"},
        {"type": "result", "t": 1.15, "cmd_id": "x", "ok": True},
        {"type": "result", "t": 2, "cmd_id": "b", "ok": False, "error": "no acknowledgement"},
        {"type": "send", "t": 2.1, "cmd_id": "c", "mode": "background"},
        {"type": "result", "t": 2.3, "cmd_id": "c", "ok": True},
        {"type": "result", "t": 2.4, "cmd_id": "c", "ok": True},
    ])
    assert data.returncode == 0
    out = data.stdout
    assert "No action-model calls recorded; this does not prove that no model ran." in out
    assert "First live command ACK: 200.0 ms from dispatch log (success)." in out
    assert "Matched live ACKs: 1 (0 failed); 1 live sends without a matched ACK; 1 dry-run ACKs." in out


def test_finishes_only_match_same_task_id_and_duplicate_start_has_unknown_duration(tmp_path):
    data = report(tmp_path, [
        {"type": "session"},
        {"type": "task_start", "t": 1, "task_id": 1},
        {"type": "task", "t": 1.2, "task_id": 2, "state": "done"},
        {"type": "task", "t": 1.25, "task_id": 1, "state": "stopped"},
        {"type": "task_start", "t": 2, "task_id": 1},
        {"type": "task", "t": 2.5, "task_id": 1, "state": "done"},
        {"type": "task", "t": 2.6, "task_id": 1, "state": "done"},
        {"type": "task_start", "t": 3, "task_id": 1},
        {"type": "task_start", "t": 3.2, "task_id": 1},
        {"type": "task", "t": 3.4, "task_id": 1, "state": "done"},
    ])
    out = data.stdout
    assert data.returncode == 0
    assert "Done: 2 paired; from task start 500.0 ms (1 measured)." in out
    assert "Stopped: 1 paired; from task start 250.0 ms (1 measured)." in out
    assert "1 task starts without a paired terminal status" in out


def test_unrecognized_strings_and_duplicate_model_completions_are_not_displayed(tmp_path):
    data = report(tmp_path, [
        {"type": "session"},
        {"type": "model_call_started", "location": "local", "call_id": "c0"},
        {"type": "model_call_started", "location": "local", "call_id": "c0"},
        {"type": "model_call", "location": "secret-location", "operation": "secret-operation",
         "outcome": "secret-outcome", "ms": 2, "call_id": "c1"},
        {"type": "model_call", "location": "secret-location", "operation": "secret-operation",
         "outcome": "secret-outcome", "ms": 2, "call_id": "c1"},
    ])
    out = data.stdout
    assert data.returncode == 0
    assert "secret-" not in out
    assert "Local: 0 finished; 1 started without a finish." in out
    assert "Unclassified: 1 finished (1 unknown)" in out and "phases: 1 other" in out


def test_errors_never_echo_paths_or_combine_sessions(tmp_path):
    out = run(tmp_path / "secret-path.jsonl")
    assert out.returncode != 0 and out.stdout == "" and "secret-path" not in out.stderr
    out = report(tmp_path, [{"type": "session"}, {"type": "heard", "text": "secret-text"}, {"type": "session"}])
    assert out.returncode != 0 and out.stdout == "" and "secret-text" not in out.stderr


def test_reports_launch_handoffs_and_stop_barrier_with_only_fixed_labels(tmp_path):
    data = report(tmp_path, [
        {"type": "session"},
        {"type": "speech_gate_action", "timing_model": "explicit_wake", "verb": "private-word"},
        {"type": "speech_gate_action", "timing_model": "held_shortcut"},
        {"type": "speech_gate_action", "timing_model": "private-model"},
        {"type": "launch_display_wait", "outcome": "ready", "ms": 12.5, "destination": "private-display"},
        {"type": "launch_view_wait", "outcome": "timeout", "ms": 550, "app": "private-app"},
        {"type": "launch_view_wait", "outcome": "private-class", "ms": 901},
        {"type": "launch_view_wait", "outcome": ["invalid"], "ms": 945},
        {"type": "stop_barrier_drained", "stop_id": "private-token", "ms": 25},
        {"type": "stop_barrier_drained", "ms": True},
    ])
    assert data.returncode == 0
    assert "private-" not in data.stdout
    assert "1 wake-addressed, 1 held" in data.stdout
    assert "Launch display handoff: ready 12.5 ms (1 measured)" in data.stdout
    assert "Launch foreground + fresh capture: timeout 550.0 ms (1 measured)" in data.stdout
    assert "Stop barrier drain before sending ACK: 25.0 ms (1 measured)" in data.stdout

def test_model_first_token_is_separate_and_p95_requires_twenty_samples(tmp_path):
    calls = [
        {"type": "model_call", "location": "local", "operation": "plan", "call_id": f"call-{n}",
         "ms": n * 20, "ttft_ms": n * 10, "outcome": "ok", "model": "private-model"}
        for n in range(1, 21)
    ]
    smaller = report(tmp_path, [{"type": "session"}, *calls[:-1]])
    assert smaller.returncode == 0 and "p95" not in smaller.stdout
    full = report(tmp_path, [
        {"type": "session"}, *calls,
        {"type": "model_call", "location": "local", "operation": "plan", "outcome": "cancelled",
         "ms": 0, "ttft_ms": 1_000_000, "endpoint": "private-address"},
    ])
    assert full.returncode == 0 and "private-" not in full.stdout
    assert "Time to first model token: 105.0 ms median, 10.0 ms to 200.0 ms (20 measured), p95 190.0 ms." in full.stdout
    assert "1000000" not in full.stdout
