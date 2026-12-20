"""Model-call display labels must never be endpoints."""
import asyncio
import json
from types import SimpleNamespace

import pytest

from skydrift.decide.systemone import SystemOneDecider
from skydrift.telemetry import model_call


def log_call(backend):
    rows = []

    def log(kind, **fields):
        rows.append({"type": kind, **fields})

    with model_call(log, backend, "decision"):
        pass
    return rows


def test_systemone_identity_is_retained_for_routing_but_hidden_in_model_logs():
    server = SystemOneDecider("http://127.0.0.1:8000/private-route")
    name = server.name
    rows = log_call(server)
    assert name == server.name == "systemone:http://127.0.0.1:8000/private-route"
    assert [row["model"] for row in rows] == ["System One", "System One"]
    assert [row["location"] for row in rows] == ["local", "local"]
    encoded = json.dumps(rows)
    assert "private-route" not in encoded and "127.0.0.1" not in encoded


@pytest.mark.parametrize(("name", "label"), [
    ("openai-compatible:https://user:private-password@example.invalid/a", "Model endpoint"),
    ("openrouter:google/gemini-3.1", "openrouter:google/gemini-3.1"),
    ("ollama:hf.co/org/model:latest", "ollama:hf.co/org/model:latest"),
])
def test_other_metadata_labels_redact_embedded_urls_but_not_model_ids(name, label):
    backend = SimpleNamespace(name=name, base_url="https://example.invalid/v1")
    rows = log_call(backend)
    assert [row["model"] for row in rows] == [label, label]
    assert [row["location"] for row in rows] == ["cloud", "cloud"]
    assert "private-password" not in json.dumps(rows)

def test_cancelled_before_producer_starts_does_not_reuse_previous_http_usage():
    backend = SimpleNamespace(name="ollama:test", base_url="http://127.0.0.1:11434/v1")
    backend.timing = SimpleNamespace(input_tokens=123, request_start=1, first_token_at=1.25)
    rows = []

    def log(kind, **fields):
        rows.append({"type": kind, **fields})

    with pytest.raises(asyncio.CancelledError):
        with model_call(log, backend, "plan", fresh_timing=True):
            raise asyncio.CancelledError
    row = rows[-1]
    assert row["outcome"] == "cancelled" and "input_tokens" not in row and "ttft_ms" not in row

    with model_call(log, backend, "plan", fresh_timing=True):
        backend.timing = SimpleNamespace(input_tokens=7, request_start=3, first_token_at=3.1)
    assert rows[-1]["input_tokens"] == 7 and rows[-1]["ttft_ms"] == 100.0
