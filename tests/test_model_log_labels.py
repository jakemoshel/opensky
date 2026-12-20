"""Model-call display labels must never be endpoints."""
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
