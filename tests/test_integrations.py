"""Integration audit: MCP discovery, leftover sockets, scripted deciders,
doctor, unreachable servers, and terminals the model must not type into."""
from __future__ import annotations

import asyncio
import json
import os
import re
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path
from tempfile import TemporaryDirectory

import httpx
import pytest

from skydrift import cli, mcp, server
from skydrift.commands import NORM1000, PIXELS, coordinate_space
from skydrift.config import DEFAULT_MODELS, Config
from skydrift.providers import VENDORS, ProviderError, get_provider
from skydrift.providers.base import Message
from skydrift.safety.gate import SENSITIVE_TYPE_APPS
from skydrift.server.dispatch import DryRunOnly
from skydrift.server.session import Session
from test_tier0_and_safety import run


@pytest.fixture
def control_dir(monkeypatch):
    """A private ~/.skydrift with a path short enough for a Unix socket."""
    with TemporaryDirectory(dir="/tmp", prefix="osd-") as name:
        directory = Path(name)
        monkeypatch.delenv("SKYDRIFT_PORT", raising=False)
        monkeypatch.delenv("SKYDRIFT_PORT", raising=False)
        for module in (server, mcp):
            monkeypatch.setattr(module, "socket_path", lambda port: directory / f"control-{port}.sock")
            monkeypatch.setattr(module, "active_socket_path", lambda: directory / "control-active.sock")
        yield directory


def age(path, seconds):
    os.utime(path, (time.time() - seconds,) * 2)


def dead_socket(path, seconds=3600):
    with socket.socket(socket.AF_UNIX) as s:
        s.bind(str(path))
    age(path, seconds)


# ------------------------------------------------------------ MCP discovery

async def brain(path, reply):
    async def answer(reader, writer):
        await reader.readline()
        writer.write(reply)
        writer.close()

    return await asyncio.start_unix_server(answer, path)


ONLINE = json.dumps({"value": {"mode": "background"}}).encode() + b"\n"
OFFLINE = b'{"offline": true}\n'


def observe():
    async def go():
        bridge = mcp.Bridge()
        try:
            return await bridge.call("observe")
        finally:
            await bridge.close()

    return go()


def test_mcp_finds_the_brain_that_has_the_app(control_dir):
    async def go():
        dead_socket(control_dir / "control-40001.sock")
        async with await brain(control_dir / "control-40002.sock", ONLINE), \
                await brain(control_dir / "control-40003.sock", OFFLINE):
            # A second brain started last, with no app connected to it.
            (control_dir / "control-active.sock").symlink_to("control-40003.sock")
            return await observe()

    assert run(go()) == {"mode": "background"}


def test_mcp_prefers_the_active_brain_then_the_newest(control_dir):
    for port, seconds in ((1, 30), (2, 10), (3, 20)):
        (control_dir / f"control-{port}.sock").touch()
        age(control_dir / f"control-{port}.sock", seconds)
    (control_dir / "control-active.sock").symlink_to("control-3.sock")
    assert [p.stem.removeprefix("control-") for p in mcp.control_sockets()] == ["active", "8765", "2", "3", "1"]


def test_mcp_does_not_repeat_a_request_that_may_have_run(control_dir):
    async def go():
        async with await brain(control_dir / "control-active.sock", b""), \
                await brain(control_dir / "control-40002.sock", ONLINE):
            return await observe()

    with pytest.raises(ValueError, match="stopped before it answered"):
        run(go())


# ---------------------------------------------------------- leftover sockets

def test_only_dead_sockets_are_removed(control_dir):
    async def go():
        dead_socket(control_dir / "control-1.sock")
        dead_socket(control_dir / "control-2.sock", seconds=5)  # may be a brain that is starting
        async with await brain(control_dir / "control-3.sock", OFFLINE):
            age(control_dir / "control-3.sock", 3600)
            server.remove_dead_sockets(control_dir)
            return sorted(p.name for p in control_dir.iterdir())

    assert run(go()) == ["control-2.sock", "control-3.sock"]


@pytest.mark.parametrize("mode, starts", [(0o755, True), (0o700, True), (0o775, False), (0o777, False)])
def test_the_data_folder_is_made_private(monkeypatch, tmp_path, mode, starts):
    """`make decider` makes ~/.skydrift with the usual 755, and the brain then refused to start."""
    monkeypatch.setattr(Path, "home", lambda: tmp_path)
    folder = tmp_path / ".skydrift"
    folder.mkdir()
    folder.chmod(mode)
    if starts:
        assert server.socket_path(1) == folder / "control-1.sock"
        assert folder.stat().st_mode & 0o777 == 0o700
    else:  # someone else may have put files in it
        with pytest.raises(PermissionError, match="must be private"):
            server.socket_path(1)


def test_sigterm_leaves_no_sockets():
    with TemporaryDirectory(dir="/tmp", prefix="osd-") as home:
        env = {**os.environ, "HOME": home, "SKYDRIFT_DECIDER": "local", "PYTHONUNBUFFERED": "1"}
        child = subprocess.Popen(
            [sys.executable, "-m", "skydrift.cli", "serve", "--port", "0", "--provider", "fake:demo"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, cwd=home)
        try:
            assert any("SKYDRIFT_READY" in line for line in child.stdout)
            assert len(list(Path(home, ".skydrift").glob("control-*.sock"))) == 2
            child.terminate()
            assert child.wait(5) == -signal.SIGTERM
            assert not list(Path(home, ".skydrift").glob("*.sock"))
        finally:
            child.kill()
            child.communicate()


# --------------------------------------------------------- scripted deciders

def test_a_scripted_decider_cannot_replace_the_risk_check():
    async def go(mode):
        s = Session(Config(provider="openrouter:x/y", decider="local"))
        s.mode = mode
        s.validate_mode = lambda _: None
        try:
            return await s.start("open the menu", decider="fake")
        finally:
            await s.close()

    with pytest.raises(DryRunOnly, match="cannot check risk"):
        run(go("background"))
    assert run(go("dry-run"))["task_id"]


@pytest.mark.parametrize("app", ["kitty", "wezterm", "hyper", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "co.zeit.hyper"])
def test_more_terminals_are_sensitive(app):
    assert app in SENSITIVE_TYPE_APPS


# ------------------------------------------------------- doctor and servers

def test_doctor_does_not_take_the_decision_model_for_a_planner(monkeypatch):
    def handle(request):
        if request.url.port == 8000:  # OpenDecider's /v1/models
            return httpx.Response(200, json={"models": [{"name": "opendecider-nano", "kind": "nano"}]})
        if request.url.port == 11434:
            return httpx.Response(200, json={"object": "list", "data": None})  # Ollama without models
        raise httpx.ConnectError("refused")

    real = httpx.AsyncClient
    monkeypatch.setattr(httpx, "AsyncClient", lambda **_: real(transport=httpx.MockTransport(handle)))
    status = dict(run(cli._local_servers(Config())))
    assert status["ollama"].startswith("reachable") and "(0 models)" in status["ollama"]
    assert status["vllm"].startswith("not running") and status["lmstudio"].startswith("not running")


def test_every_vendor_with_a_key_can_be_pinged():
    assert cli.DEFAULT_PING_MODELS.keys() == cli.KEY_ENV_FOR.keys()


def test_the_app_and_the_brain_agree_on_every_provider():
    app = Path(__file__).parents[1] / "app" / "Sources"
    launch = (app / "SkydriftCore" / "BrainLaunch.swift").read_text()
    catalog = (app / "SkydriftClient" / "UI" / "BrainCatalog.swift").read_text()
    offered = re.findall(r'vendor: "([^"]+)", keyAccount: (?:"(\w+)"|nil),\s*defaultModel: "([^"]+)"', launch)
    offered += re.findall(r'BrainChoice\(id: "([^"]+)", name: "[^"]+", keyAccount: (?:"(\w+)"|nil), defaultModel: "([^"]+)"', catalog)
    assert {v for v, *_ in offered} == {
        "openrouter", "openai", "anthropic", "gemini", "ollama", "fake", "codex", "deepseek", "vercel-ai-gateway",
    }
    cfg = Config()
    for vendor, key, model in offered:
        assert vendor in VENDORS
        assert (key or None) == (cfg.key_envs[vendor][0] if vendor in cfg.key_envs else None), vendor
        if vendor in cli.DEFAULT_PING_MODELS:
            assert cli.DEFAULT_PING_MODELS[vendor] == f"{vendor}:{model}"
        if vendor in DEFAULT_MODELS:
            assert DEFAULT_MODELS[vendor] == model
    assert coordinate_space(get_provider("deepseek", cfg)) == PIXELS
    assert coordinate_space(get_provider("ollama:qwen3-vl:2b", cfg)) == NORM1000


def test_an_unreachable_server_is_named():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    cfg = Config(base_urls={"ollama": f"http://127.0.0.1:{port}/v1"})

    async def go():
        async for _ in get_provider("ollama:qwen3-vl:2b", cfg).stream([Message("user", "hi")]):
            pass

    with pytest.raises(ProviderError, match=f"cannot reach 127.0.0.1:{port}. Is it running?"):
        run(go())
