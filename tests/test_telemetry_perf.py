"""Tests for compiled regex secret redaction in Telemetry."""
from __future__ import annotations

from skydrift.clock import SessionClock
from skydrift.telemetry import Telemetry, read_run


def test_telemetry_redacts_zero_one_and_many_secrets(tmp_path):
    tel = Telemetry(tmp_path, SessionClock(), enabled=True)
    tel.event("a", text="nothing hidden")
    tel.hide("alpha")
    tel.event("b", text="keep alpha out")
    tel.hide("beta", "alpha_longer", "a+b(c)[d].*$")
    tel.event("c", text="alpha_longer and alpha and beta and a+b(c)[d].*$")
    tel.close()

    rows = read_run(tel.path)
    assert rows[0]["text"] == "nothing hidden"
    assert rows[1]["text"] == "keep [hidden] out"
    assert rows[2]["text"] == "[hidden] and [hidden] and [hidden] and [hidden]"


def test_telemetry_recompiles_if_hidden_reassigned_directly(tmp_path):
    tel = Telemetry(tmp_path, SessionClock(), enabled=True)
    tel.hide("first", "second")
    tel.event("e1", text="first second third")
    tel.hidden = frozenset({"third", "fourth"})
    tel.event("e2", text="first third fourth")
    tel.close()

    rows = read_run(tel.path)
    assert rows[0]["text"] == "[hidden] [hidden] third"
    assert rows[1]["text"] == "first [hidden] [hidden]"


def test_telemetry_large_secret_set(tmp_path):
    tel = Telemetry(tmp_path, SessionClock(), enabled=True)
    secrets = [f"secret_token_{i:04d}_xyz" for i in range(500)]
    tel.hide(*secrets)
    tel.event("huge", text=f"saw {secrets[0]} and {secrets[499]} ok")
    tel.close()

    rows = read_run(tel.path)
    assert rows[0]["text"] == "saw [hidden] and [hidden] ok"
