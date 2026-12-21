"""The session sends bounded config categories, not URLs, models or secrets."""
import asyncio
import json

import pytest

from skydrift.config import Config, load_config
from skydrift.server.model_configuration import describe_model_configuration
from skydrift.server.session import Session


def test_managed_kinglet_is_independent_of_the_backup(tmp_path, monkeypatch):
    config_file = tmp_path / "config.toml"
    backup = "vercel-ai-gateway:test"
    monkeypatch.setenv("SKYDRIFT_KINGLET_ENABLED", "1")
    cfg = load_config(config_file, {"provider": backup})
    assert cfg.provider == backup
    assert cfg.vision_decider == "systemone:http://127.0.0.1:8001?images=1"

    custom = "systemone:http://localhost:8008?images=1"
    config_file.write_text(f'vision_decider = "{custom}"\n')
    assert load_config(config_file, {"provider": "none"}).vision_decider == custom

    monkeypatch.setenv("SKYDRIFT_KINGLET_ENABLED", "0")
    cfg = load_config(config_file, {"provider": backup})
    assert cfg.provider == backup and cfg.vision_decider == ""

    monkeypatch.delenv("SKYDRIFT_KINGLET_ENABLED")
    assert load_config(config_file).vision_decider == custom


def test_unconfigured_and_partial_services_are_distinct(monkeypatch):
    monkeypatch.delenv("SKYDRIFT_OPENROUTER_BASE_URL", raising=False)
    config = Config()
    assert describe_model_configuration(config) == {
        "planner": "not_configured", "workflow": "not_configured", "text_decider": "loopback",
        "timing": "not_configured", "vision": "not_configured",
    }
    config.vision_decider = "systemone:http://127.0.0.1:8001?images=0&model=private"
    assert describe_model_configuration(config)["vision"] == "images_disabled"
    config.vision_decider = "systemone:http://[::1]:8001?images=TRUE"
    config.timing_gate_url = "http://127.0.0.4:8001"
    assert describe_model_configuration(config)["vision"] == describe_model_configuration(config)["timing"] == "loopback"


@pytest.mark.parametrize(("timing", "vision", "reason"), [
    ("https://external.example/model", "systemone:https://external.example/api?images=1", "non_loopback_unsupported"),
    ("http://[unclosed", "systemone:http://[unclosed?images=1", "unsupported"),
    ("http://user:secret@localhost:8001/", "systemone:http://user:secret@localhost:8001/?images=1", "unsupported"),
    ("ftp://localhost:8001", "structured:ollama:vision", "unsupported"),
    (123, [], "unsupported"),
])
def test_local_service_requirements_at_handshake(timing, vision, reason):
    config = Config(timing_gate_url=timing, vision_decider=vision)
    status = describe_model_configuration(config)
    assert status["timing"] == status["vision"] == reason


def test_planner_uses_its_effective_adapter_endpoint_not_its_name(monkeypatch):
    config = Config(provider="ollama:private")
    monkeypatch.setenv("SKYDRIFT_OLLAMA_BASE_URL", "https://external.example/endpoint")
    assert describe_model_configuration(config)["planner"] == "non_loopback"
    config.provider = "openai-responses:private"
    monkeypatch.setenv("SKYDRIFT_OPENAI_BASE_URL", "http://localhost:8377/v1")
    assert describe_model_configuration(config)["planner"] == "loopback"
    config.provider = "codex"
    assert describe_model_configuration(config)["planner"] == "unknown"
    config.provider = "fake:demo"
    config.decider = "local"
    status = describe_model_configuration(config)
    assert status["planner"] == "scripted" and status["text_decider"] == "built_in"


def test_created_payload_adds_only_safe_labels_without_probing(monkeypatch):
    async def run():
        config = Config(
            provider="ollama:private-model", decider="local",
            timing_gate_url="http://localhost:8001/private-route",
            vision_decider="systemone:http://localhost:8001/private-route?images=yes&model=private-id",
        )
        monkeypatch.setenv("SKYDRIFT_OLLAMA_BASE_URL", "https://secret.example/private-key")
        s = Session(config)
        emitted = {}

        async def emit(kind, /, **data):
            emitted[kind] = data
            return True

        def no_provider(*args, **kwargs):
            raise AssertionError("configuration reporting must not instantiate providers")

        monkeypatch.setattr(s, "emit", emit)
        monkeypatch.setattr("skydrift.server.session.get_provider", no_provider)
        monkeypatch.setattr("skydrift.server.session.get_decider", no_provider)
        monkeypatch.setattr("skydrift.server.session.client", no_provider)
        try:
            await s.create({})
            packet = emitted["session.created"]
            assert packet["provider"] == config.provider and packet["speech_previews"] is True
            config_status = packet["model_configuration"]
            assert config_status == {
                "planner": "non_loopback", "workflow": "not_configured", "text_decider": "built_in",
                "timing": "loopback", "vision": "loopback",
            }
            assert "private" not in json.dumps(config_status) and "secret" not in json.dumps(config_status)
        finally:
            await s.close()

    asyncio.run(run())
