"""Regression tests for the full-stack review: silent failures, commands said
into a text field, spoken "stop", app context for the gate, per-task modes,
text during a live session, and the takeover race."""
from __future__ import annotations

import asyncio
import json
import types
from io import BytesIO

import pytest
from PIL import Image

from skydrift.brain.prompt import SYSTEM_PROMPT, system_prompt
from skydrift.commands import Command, parse_line
from skydrift.config import Config
from skydrift.decide.fake import FakeDecider
from skydrift.decide.local import LocalDecider
from skydrift.live.agent import LIVE_PROMPT, LiveAgent
from skydrift.mcp import build
from skydrift.providers.base import ProviderError
from skydrift.providers.fake import FakeProvider
from skydrift.router import route_utterance
from skydrift.server.dispatch import WireGate
from skydrift.server.session import HEADER, Session, is_stop_phrase
from skydrift.types import Frame
from test_tier0_and_safety import run, ws_client, ws_send, ws_until

BUTTON = {"role": "AXButton", "x": 10, "y": 10, "w": 60, "h": 20}


def jpeg(color="white", size=(128, 96)):
    buf = BytesIO()
    Image.new("RGB", size, color).save(buf, "JPEG")
    return buf.getvalue()


# Named like a real model, since a scripted one may not act outside dry-run.
# `planner` replaces it before anything could call it.
REAL = Config(provider="ollama:test", decider="local")


async def push_frame(ws, s, seq=1):
    await ws.send(HEADER.pack(1, 0.5, seq) + jpeg())
    await s.ring.wait_first()


async def reply(ws, cmd, error=""):
    await ws_send(ws, "computer.command.results",
                  results=[dict(cmd_id=cmd["cmd_id"], at=1, ok=not error, error=error)])


async def next_command(ws):
    return (await ws_until(ws, "computer.commands"))["cmds"][0]


async def next_event(ws, *kinds):
    async with asyncio.timeout(3):
        while True:
            event = json.loads(await ws.recv())
            if event["type"] in kinds:
                return event["type"], event["data"]


def planner(monkeypatch, *turns):
    """Script the planner, one string per turn. Returns the tasks it was given."""
    seen = []

    class Planner(FakeProvider):
        async def stream(self, messages, **kw):
            seen.append(messages[-1].content)
            yield turns[min(len(seen), len(turns)) - 1]

    monkeypatch.setattr("skydrift.server.session.get_provider", lambda *_: Planner())
    return seen


# ------------------------------------------------------------------ P0-1

def test_missing_app_falls_through_to_the_planner(monkeypatch):
    planner(monkeypatch, 'done "ok"\n')

    async def go():
        async with ws_client() as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "input.text.final", text="open Inbox")
            cmd = await next_command(ws)
            assert cmd["line"] == 'open_app "Inbox"'
            await reply(ws, cmd, "app_not_installed")
            kind, data = await next_event(ws, "error", "task.updated")
            assert kind == "task.updated" and data["title"] == "open Inbox"

    run(go())


def test_planner_goes_on_when_its_own_open_app_finds_nothing(monkeypatch):
    seen = planner(monkeypatch, 'open_app "Inbox"\n', "wait 1\n", 'done "ok"\n')

    async def go():
        async with ws_client(capabilities=["live"]) as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "input.text.append", text="show my inbox")
            await reply(ws, await next_command(ws), "app_not_installed")
            assert (await next_command(ws))["line"] == "wait 1"
            assert "app_not_installed" in seen[1]

    run(go())


@pytest.mark.parametrize("text, extra, error, message", [
    ("maximize", {}, "no_window", "Couldn't move the window: no window"),
    ("scroll down", {}, "stale_target", "Couldn't scroll: stale target"),
    ("type see you at five", dict(focused_is_text=True, app_name="Notes"), "no_target_app", "Couldn't type that: no target app"),
    ("open Safari", {}, "launch_failed", "Couldn't open that app: launch failed"),
])
def test_direct_command_errors_reach_the_user(text, extra, error, message):
    async def go():
        async with ws_client() as (ws, s):
            await ws_send(ws, "input.text.final", text=text, **extra)
            await reply(ws, await next_command(ws), error)
            assert await ws_until(ws, "error") == dict(code="command_failed", message=message)
            assert s.job is None

    run(go())


def test_declined_confirmation_is_not_an_error_but_a_blocked_command_is():
    async def go():
        async with ws_client(mode="background") as (ws, s):
            await ws_send(ws, "input.text.final", text="close tab")
            c = await ws_until(ws, "confirm.request")
            assert c["countdown_s"] == 10
            await ws_send(ws, "confirm.reply", confirm_id=c["confirm_id"], approved=False)
            kind, _ = await next_event(ws, "error", "computer.label.updated")
            assert kind == "computer.label.updated"

            await ws_send(ws, "input.text.final", text="type sudo reboot", focused_is_text=True, app_name="Notes")
            assert "blocked for safety" in (await ws_until(ws, "error", code="command_failed"))["message"]

    run(go())


# ------------------------------------------------------------------ P0-2

@pytest.mark.parametrize("text", [
    "hey mac, reply to this email", "Hey Skydrift what does this mean", "skydive book a table", "skydrift fix this",
    "hey skydive make it shorter", "summarize this page", "please summarize this screen", "explain this", "Explain this.",
    "close this window", "quit Spotify", "search for flights to Tokyo", "search the web for jev", "open the latest invoice",
    "play some jazz", "pause", "pause the music", "take a screenshot", "copy region", "copy this region",
    "draw a box around the total", "label the sidebar", "what's on my screen",
])
def test_commands_said_into_a_text_field_are_not_typed(text):
    shortcuts = {"search the web for jev", "draw a box around the total"}
    expected = "shortcut" if text in shortcuts else "vision_cua"
    assert run(route_utterance(text, focused_is_text=True, app_name="Notes")).mode == expected


@pytest.mark.parametrize("text", [
    "please send me the report", "can we meet at 5", "can you explain this to the team", "I will open the store at nine",
    "let's search for a better option", "open to hearing your ideas about this on Monday", "the play was great", "could you open the door for them",
    "explain this to your manager before Monday", "we should close this window of opportunity", "skydiving was fun",
])
def test_prose_said_into_the_prompt_box_of_an_ai_app_is_typed(text):
    for decider in (None, LocalDecider(), FakeDecider()):
        assert run(route_utterance(text, focused_is_text=True, app_name="Claude", decider=decider)).mode == "dictate"


def test_a_real_decider_settles_ambiguous_focused_text():
    for choice, mode in (("command", "vision_cua"), ("dictate", "dictate")):
        d = FakeDecider({"focused_intent": choice})
        assert run(route_utterance("make the title bold", focused_is_text=True, app_name="Claude", decider=d)).mode == mode
        assert d.calls[0]["questions"] == ["focused_intent"]
    # Clear commands never wait for it, and a slow one means prose.
    d = FakeDecider({"focused_intent": "dictate"})
    assert run(route_utterance("summarize this page", focused_is_text=True, app_name="Claude", decider=d)).mode == "vision_cua"
    assert d.calls == []
    slow = FakeDecider({"focused_intent": "command"}, delay_s=1)
    assert run(route_utterance("make the title bold", focused_is_text=True, app_name="Claude", decider=slow, timeout_s=0.01)).mode == "dictate"


# ------------------------------------------------------------------ P0-3

def test_stop_phrases():
    for text in ("stop", "Stop.", "cancel", "cancel that", "never mind", "nevermind", "wait!", "abort", "stop it",
                 "stop everything", "hey mac, stop", "please stop"):
        assert is_stop_phrase(text), text
    for text in ("stop the music", "cancel my subscription", "wait for me", "", "stopwatch", "hey mac"):
        assert not is_stop_phrase(text), text


def test_spoken_stop_ends_the_task_and_starts_none(monkeypatch):
    hold = asyncio.Event()

    class Slow(FakeProvider):
        async def stream(self, *a, **kw):
            await hold.wait()
            yield 'done "x"'

    monkeypatch.setattr("skydrift.server.session.get_provider", lambda *_: Slow())

    async def go():
        async with ws_client() as (ws, s):
            await push_frame(ws, s)
            for i, text in enumerate(("stop", "Cancel that.", "never mind")):
                await ws_send(ws, "input.text.append", text=f"book flight {i}")
                await ws_until(ws, "task.updated", title=f"book flight {i}", state="active")
                await ws_until(ws, "computer.label.updated", label="Thinking")
                await ws_send(ws, "input.text.final", text=text, focused_is_text=i == 1, app_name="Notes")
                await ws_until(ws, "task.updated", title=f"book flight {i}", state="stopped")
                await ws_until(ws, "computer.label.updated", label="Listening")
                assert s.current is None and s.job.done()
            # Nothing running: still no task and nothing typed.
            await ws_send(ws, "input.text.append", text="stop")
            await ws_send(ws, "input.text.append", text="scroll down")
            assert (await next_command(ws))["line"].startswith("scroll")
            assert len(s.tasks.list()) == 3

    run(go())


def test_transcribed_stop_starts_no_task():
    async def go():
        s = Session(Config(provider="fake", decider="fake", stt="fake:stop"))
        await s.listen(bytes(160))
        assert s.job is None and s.tasks.list() == []
        await s.close()

    run(go())


# ------------------------------------------------------------------ P0-4

def test_builtin_rules_never_choose_a_button():
    snapshot = {"app": "Mail", "elements": [dict(BUTTON, title="Delete draft"), dict(BUTTON, title="Save draft", x=100)]}

    async def go():
        s = Session(Config(provider="fake", decider="local"))
        assert await s._tier1_ax_choose("draft", snapshot) is None
        await s.close()

    run(go())


# ------------------------------------------------------------------ P0-5

@pytest.mark.parametrize("app", ["Terminal", "iTerm2", "Warp", "Ghostty", "Alacritty", "System Settings"])
def test_planner_type_into_a_sensitive_app_asks_first(monkeypatch, app):
    planner(monkeypatch, 'type "ls"\n', 'done "ok"\n')

    async def go():
        async with ws_client(REAL, mode="background", capabilities=["live"]) as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "client.state", frontmost_app=app, held=[])
            await ws_send(ws, "input.text.append", text="list my files")
            kind, data = await next_event(ws, "confirm.request", "computer.commands")
            assert kind == "confirm.request" and 'type "ls"' in data["summary"]

    run(go())


def test_planner_type_right_after_opening_a_terminal_asks_first(monkeypatch):
    # Both lines come in one turn: `type` is assessed while Notes is still in front.
    planner(monkeypatch, 'open_app "Terminal"\ntype "ls"\n')

    async def go():
        async with ws_client(REAL, mode="background", capabilities=["live"]) as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "client.state", frontmost_app="Notes", held=[])
            await ws_send(ws, "input.text.append", text="list my files")
            cmd = await next_command(ws)
            assert cmd["line"] == 'open_app "Terminal"'
            await reply(ws, cmd)
            kind, _ = await next_event(ws, "confirm.request", "computer.commands")
            assert kind == "confirm.request"

    run(go())


def test_gate_fills_the_app_for_every_verb_in_order():
    def app_for(line, **kw):
        s = Session(Config())
        s.state.update(kw.get("state", {}))
        s.last_ax_app, s.target_app = kw.get("ax", ""), kw.get("target")
        cmd = parse_line(line)
        run(WireGate(s, FakeDecider({"risk": 0})).assess(cmd))
        return cmd.app

    for line in ('type "hi"', "press tab", "click 5 5", "scroll 5 5 0 10", "drag 1 1 9 9"):
        assert app_for(line, state={"frontmost_app": "Notes"}, ax="Mail", target="Safari") == "Notes"
        assert app_for(line, ax="Mail", target="Safari") == "Mail"
        assert app_for(line, target="Safari") == "Safari"
    # Our own popover in front says nothing about where the input goes.
    assert app_for('type "hi"', state={"frontmost_app": "Skydrift"}, ax="Terminal") == "Terminal"
    # An app the caller named stays.
    s = Session(Config())
    s.state["frontmost_app"] = "Notes"
    named = Command("type", {"text": "hi"}, 'type "hi"', app="Terminal")
    assert run(WireGate(s, FakeDecider({"risk": 0})).assess(named)).action == "confirm" and named.app == "Terminal"


def test_each_planner_turn_gets_fresh_button_labels(monkeypatch):
    planner(monkeypatch, "click 40 20\n")

    async def go():
        async with ws_client(REAL, mode="background") as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "client.state", frontmost_app="Mail", held=[])
            await ws_send(ws, "input.text.append", text="clean up")
            q = await ws_until(ws, "ax.query")
            await ws_send(ws, "ax.result", query_id=q["query_id"], app="Mail", elements=[dict(BUTTON, title="Next")])
            await reply(ws, await next_command(ws))
            # Same place on screen, but the dialog now shows Delete.
            q = await ws_until(ws, "ax.query")
            await ws_send(ws, "ax.result", query_id=q["query_id"], app="Mail", elements=[dict(BUTTON, title="Delete")])
            kind, data = await next_event(ws, "confirm.request", "computer.commands")
            assert kind == "confirm.request" and "[Delete]" in data["summary"]

    run(go())


def test_a_silent_client_neither_stalls_a_turn_nor_keeps_old_labels():
    async def go():
        s = Session(Config())
        s.capabilities = {"ax.query"}
        s.last_ax_elements, s.last_ax_app, s.last_ax_t = [dict(BUTTON, title="Next")], "Mail", s.clock.now()
        t0 = asyncio.get_running_loop().time()
        await s.refresh_ax()
        assert asyncio.get_running_loop().time() - t0 < 1
        assert s.last_ax_elements  # nothing happened since the snapshot: still good
        s.acted.append((s.clock.now(), "click", "click 1 1"))
        await s.refresh_ax()
        assert s.last_ax_elements == []

        s.last_ax_elements = [dict(BUTTON, title="Next")]
        await s.receive(json.dumps(dict(type="client.state", data=dict(frontmost_app="Skydrift"))))
        assert s.last_ax_elements
        await s.receive(json.dumps(dict(type="client.state", data=dict(frontmost_app="Safari"))))
        assert s.last_ax_elements == []
        await s.close()

    run(go())


# ------------------------------------------------------------------ P0-6

def test_prompts_teach_every_command():
    for space in ("pixels", "norm1000"):
        prompt = system_prompt(space)
        for line in ('box X Y W H ["text"]', 'label X Y "text"', "copy_region X Y W H", "tile left|right|max|main", 'open_app "Name"'):
            assert line in prompt
    for word in ("box", "label", "copy_region", "tile", "open_app"):
        assert word in LIVE_PROMPT
    for prompt in (SYSTEM_PROMPT, LIVE_PROMPT):
        assert "You are OpenSkyDiver" in prompt
    assert "cmd+space" not in SYSTEM_PROMPT


def test_live_regions_are_read_on_the_grid():
    async def go():
        s = Session(Config())
        s.ring.push(Frame(jpeg(size=(1280, 800)), 1280, 800, s.clock.now()))
        agent = LiveAgent(s, types.SimpleNamespace(name="fake:x"), None, None)
        assert await agent._resolve_line('box 500 900 100 50 "Total"') == ('box 640 720 128 40 "Total"', None)
        assert await agent._resolve_line("copy_region 0 0 1000 1000") == ("copy_region 0 0 1280 800", None)
        assert await agent._resolve_line('open_app "Notes"') == ('open_app "Notes"', None)
        assert (await agent._resolve_line("click 10 10"))[0] is None
        await s.close()

    run(go())


# ------------------------------------------------------------------ P1

def test_planner_error_reaches_the_user(monkeypatch):
    class Broken(FakeProvider):
        async def stream(self, *a, **kw):
            raise ProviderError("OpenRouter: no credits left")
            yield

    monkeypatch.setattr("skydrift.server.session.get_provider", lambda *_: Broken())

    async def go():
        async with ws_client(capabilities=["live"]) as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "input.text.append", text="do a thing")
            assert await ws_until(ws, "error") == dict(code="error", message="OpenRouter: no credits left")
            done = await ws_until(ws, "task.updated", state="stopped")
            assert done["notes"] == ["OpenRouter: no credits left"]

    run(go())


def test_mcp_task_runs_in_the_apps_mode_by_default():
    calls = []

    class Bridge:
        async def call(self, op, **args):
            calls.append((op, args))
            return {}

        async def close(self):
            pass

    async def go():
        m = build(Bridge())
        await m.call_tool("skydrift_run_task", {"text": "hello"})
        await m.call_tool("skydrift_run_task", {"text": "hello", "mode": "dry-run"})

    run(go())
    assert [a["mode"] for _, a in calls] == [None, "dry-run"]


def test_a_per_task_mode_ends_with_the_task(monkeypatch):
    planner(monkeypatch, "wait 1\n", 'done "ok"\n')

    async def go():
        async with ws_client(REAL, mode="background", capabilities=["live"]) as (ws, s):
            await push_frame(ws, s)
            # It ends by itself.
            await s.call("run_task", text="one", mode="dry-run")
            assert s.mode == "dry-run"
            for _ in range(2):
                await reply(ws, await next_command(ws))
            await s.job
            assert s.mode == "background"
            # Stopped before its first step, and while it waits for a command.
            await s.call("run_task", text="two", mode="dry-run")
            await s.call("stop")
            assert s.mode == "background"
            # Without a mode, the session's own.
            await s.start("three")
            assert s.mode == "background" and s._restore_to is None
            await s.call("stop")

            # Consent withdrawn during the task: never back to drive.
            s.consent, s.mode = True, "drive"
            await s.start("four", mode="dry-run")
            await ws_send(ws, "client.state", drive_consent=False)
            await asyncio.sleep(0.05)
            await s.call("stop")
            assert s.mode == "dry-run"

    run(go())


def test_text_goes_to_the_live_session_while_it_is_on():
    sent = []

    async def send_text(text):
        sent.append(text)
        if text == "fail":
            raise ProviderError("gone")

    async def go():
        async with ws_client() as (ws, s):
            s.live = types.SimpleNamespace(backend=types.SimpleNamespace(send_text=send_text), cancel_tools=lambda: None)
            s.fastpath.preferences["ship it"] = "click Deploy"
            for kind, text, want in (
                ("input.text.append", "ship it", "click Deploy"),
                ("input.text.final", "what is this", "what is this"),
                ("input.text.final", "fail", "fail"),
            ):
                await ws_send(ws, kind, text=text)
                async with asyncio.timeout(2):
                    while want not in sent:
                        await asyncio.sleep(0.01)
            assert sent == ["click Deploy", "what is this", "fail"]
            assert (await ws_until(ws, "error"))["code"] == "live_text"
            assert s.job is None and s.tasks.list() == []
            # "stop" still stops the work, live or not.
            await ws_send(ws, "input.text.final", text="stop")
            await asyncio.sleep(0.05)
            assert len(sent) == 3
            s.live = None

    run(go())


# --------------------------------------------------------------- takeover race

def test_takeover_drops_an_utterance_still_being_routed(monkeypatch):
    class SlowRouter(FakeDecider):
        async def decide(self, *a, **kw):
            self.calls.append({})
            await asyncio.sleep(0.2)
            return await super().decide(*a, **kw)

    decider = SlowRouter({"addressed_to_agent": 0.9})
    monkeypatch.setattr("skydrift.server.session.get_decider", lambda *_: decider)

    async def go():
        async with ws_client() as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "input.text.final", text="the blue one over there")
            async with asyncio.timeout(2):
                while not decider.calls:
                    await asyncio.sleep(0.01)
            before = s.generation
            await ws_send(ws, "computer.input.nack", scope="user-input", cmd_ids=[])
            await ws_until(ws, "computer.label.updated", label="Paused")
            await asyncio.sleep(0.3)
            assert s.generation > before and s._queued_utterance is None and s._active_utterance_step is None
            assert s.job is None and s.tasks.list() == []

    run(go())
