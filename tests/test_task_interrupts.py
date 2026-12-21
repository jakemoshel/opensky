"""Speech while a task runs, site phrases, the planner grid and the warm decision model."""
import asyncio

import pytest

from skydrift.brain.prompt import build_context
from skydrift.config import Config
from skydrift.decide.base import Answer
from skydrift.fastpath import FastPath
from skydrift.router import is_addressed_to_agent, route_utterance
from skydrift.server import session as session_module
from skydrift.types import DisplayGeometry, Frame
from skydrift.providers.fake import FakeProvider
from test_review_fixes import next_event, push_frame, reply
from test_tier0_and_safety import run, ws_client, ws_send, ws_until


class Judge:
    """A decision model that says how likely a sentence is meant for the app."""

    name = "judge"

    def __init__(self, probability=None):
        self.probability, self.asked = probability, []

    async def decide(self, questions, *, text="", images=(), state=None):
        self.asked.append(text)
        if self.probability is None:
            raise ConnectionError("not running")
        return [Answer(name=q.name, kind=q.kind, probability=self.probability) for q in questions]


# ------------------------------------------------------------------ planner grid
def frame():
    display = DisplayGeometry(display_id=1, x=0, y=0, width_pt=1470, height_pt=956, scale=2)
    return Frame(seq=1, t=1.0, width=1280, height=800, jpeg=b"", display=display)


def context(space):
    return build_context(task="t", frame=frame(), turn=1, max_turns=6, held="none", confirmed=[], feedback=[], space=space)


def test_grid_prompt_names_no_other_scale():
    text = context("norm1000")
    assert "0-1000 grid" in text
    for size in ("1280", "800", "1470", "956", "px", " pt"):
        assert size not in text


def test_pixel_prompt_keeps_the_sizes():
    assert "Screenshot: 1280x800 px of display 1 (1470x956 pt), captured at t=1.00s" in context("pixels")


# ------------------------------------------------------------------ sites
@pytest.mark.parametrize("text", [
    "open up youtube.com", "Open up YouTube", "open youtube dot com", "Open YouTube dot com.", "just open youtube.com",
    "Uh, open youtube.com", "Yeah, open youtube.com", "Could you open youtube.com for me?", "open youtube.com in a new tab",
    "open youtube.com in my browser", "Open the YouTube website", "open youtube website", "open the youtube.com",
    "take me to youtube.com", "pull up youtube", "open you tube.com", "Okay, just open up youtube.com for me please",
])
def test_a_site_opens_at_once_however_it_is_asked(text):
    result = FastPath().match(text)
    assert result is not None and [c.verb for c in result.commands] == ["open_url"], text
    assert "youtube.com" in result.commands[0].args["url"].lower()


def test_a_site_request_keeps_its_browser_and_page():
    cmd = FastPath().match("open up github.com/openai/codex in Chrome for me").commands[0]
    assert cmd.args == {"url": "https://github.com/openai/codex", "app": "Google Chrome"}


@pytest.mark.parametrize("text", [
    "open youtube.com and play a video", "open the door for me", "pull up a chair", "take me to the airport",
    "don't open youtube.com", "just open it", "I opened youtube.com yesterday", "open the website", "pull up my notes",
])
def test_other_sentences_are_no_site_request(text):
    result = FastPath().match(text)
    assert result is None or result.commands[0].verb != "open_url"


def test_search_words_stay_as_spoken():
    cmd = FastPath().match("search google for how to open links in a new tab").commands[0]
    assert cmd.args["url"].endswith("q=how+to+open+links+in+a+new+tab")


# ------------------------------------------------------------------ who is spoken to
def test_while_a_task_runs_the_decision_model_judges_questions_and_requests():
    async def go():
        for text in ("can you pass me the salt?", "what's for dinner?", "open the door please"):
            assert await is_addressed_to_agent(text, decider=Judge(0.2))  # idle: as before
            assert not await is_addressed_to_agent(text, decider=Judge(0.2), task_running=True)
            assert await is_addressed_to_agent(text, decider=Judge(0.9), task_running=True)
            assert not await is_addressed_to_agent(text, decider=Judge(None), task_running=True)
    run(go())


def test_midrun_shortcuts_and_dictation_need_addressing():
    async def go():
        for text in ("scroll down", "type hello"):
            context = dict(task_running=True, focused_is_text=True, app_name="Notes")
            assert not (await route_utterance(text, decider=Judge(0.1), **context)).addressed
            assert (await route_utterance(text, decider=Judge(0.1), explicit=True, **context)).addressed
    run(go())


def test_a_wake_word_always_counts():
    assert run(is_addressed_to_agent("Hey Skydive, the other one", decider=Judge(0.1), task_running=True))


def test_a_focused_field_does_not_make_talk_dictation_while_a_task_runs():
    async def go():
        talk = "yeah I saw that movie yesterday"
        assert (await route_utterance(talk, focused_is_text=True, app_name="Claude", decider=Judge(0.1))).mode == "dictate"
        assert not (await route_utterance(talk, focused_is_text=True, app_name="Claude", decider=Judge(0.1), task_running=True)).addressed
        typed = await route_utterance(talk, focused_is_text=True, app_name="Claude", decider=Judge(0.1), task_running=True, explicit=True)
        assert typed.addressed
    run(go())


# ------------------------------------------------------------------ the running task
class Waiting(FakeProvider):
    """Sends one command, then thinks until the test ends."""

    started = None
    requests: list

    async def stream(self, messages, **kw):
        self.requests.append(messages[1].content)
        if len(self.requests) == 1:
            yield "wait 50\n"
            self.started.set()
            await asyncio.Event().wait()
        yield 'done "ok"\n'


@pytest.fixture
def planner(monkeypatch):
    provider = Waiting()
    provider.requests, provider.started = [], asyncio.Event()
    monkeypatch.setattr(session_module, "get_provider", lambda *a, **k: provider)
    return provider


async def begin(ws, s, planner):
    await push_frame(ws, s)
    await ws_send(ws, "input.text.final", text="open the second pull request", app_name="Dia", app_pid=10)
    _, data = await next_event(ws, "computer.commands")
    await reply(ws, data["cmds"][0])
    await asyncio.wait_for(planner.started.wait(), 2)


async def labels_until_quiet(ws):
    seen = []
    while True:
        try:
            _, data = await asyncio.wait_for(next_event(ws, "computer.label.updated"), 0.3)
        except TimeoutError:
            return seen
        seen.append(data["label"])


def test_talk_to_someone_else_leaves_the_task_running(planner, monkeypatch):
    monkeypatch.setattr(session_module, "get_decider", lambda *a, **k: Judge(0.1))

    async def go():
        async with ws_client(Config(provider="fake", decider="local")) as (ws, s):
            await begin(ws, s, planner)
            s.last_ax_elements = before = [{"title": "Merge", "x": 1, "y": 1, "w": 5, "h": 5}]
            await ws_send(ws, "input.text.final", text="can you pass me the salt?", app_name="Messages", app_pid=20,
                          ax_snapshot={"app": "Messages", "elements": [{"title": "Send", "x": 1, "y": 1, "w": 5, "h": 5}]})
            # "Listening" or "Paused" would make the Mac app drop the running command.
            assert not {"Listening", "Paused"} & set(await labels_until_quiet(ws))
            assert s.job is not None and not s.job.done()
            # The safety checks must keep judging clicks by the task's own app.
            assert (s.bound_app, s.bound_pid, s.last_ax_elements) == ("Dia", 10, before)
    run(go())


def test_a_new_request_pauses_the_client_before_it_starts(planner, monkeypatch):
    monkeypatch.setattr(session_module, "get_decider", lambda *a, **k: Judge(0.9))

    async def go():
        async with ws_client(Config(provider="fake", decider="local")) as (ws, s):
            await begin(ws, s, planner)
            await ws_send(ws, "input.text.final", text="scroll down", app_name="Dia", app_pid=10)
            _, data = await next_event(ws, "computer.label.updated")
            while data["label"] in ("Thinking", "Working"):
                _, data = await next_event(ws, "computer.label.updated")
            assert data["label"] == "Paused"
            _, data = await next_event(ws, "computer.commands")
            assert data["cmds"][0]["line"].startswith("scroll")
            assert s.paused_task == "open the second pull request"
            await reply(ws, data["cmds"][0])
    run(go())


def test_stop_ends_the_task_whatever_the_model_thinks(planner, monkeypatch):
    monkeypatch.setattr(session_module, "get_decider", lambda *a, **k: Judge(0.0))

    async def go():
        async with ws_client(Config(provider="fake", decider="local")) as (ws, s):
            await begin(ws, s, planner)
            await ws_send(ws, "input.text.final", text="Stop.", app_name="Dia")
            await ws_until(ws, "computer.label.updated", label="Listening")
            assert s.job.done() and s.current is None
    run(go())


def test_talk_during_a_direct_command_leaves_it_alone(monkeypatch):
    monkeypatch.setattr(session_module, "get_decider", lambda *a, **k: Judge(0.1))

    async def go():
        async with ws_client(Config(provider="fake", decider="local")) as (ws, s):
            await push_frame(ws, s)
            await ws_send(ws, "input.text.final", text="scroll down", app_name="Dia")
            _, data = await next_event(ws, "computer.commands")
            await ws_send(ws, "input.text.final", text="yeah I saw that movie yesterday", app_name="Dia")
            assert await labels_until_quiet(ws) == []
            assert s.cmd_id in s.pending  # still waiting for this answer
            await reply(ws, data["cmds"][0])
            await ws_until(ws, "computer.label.updated", label="Listening")
    run(go())


def test_talk_does_not_replace_a_request_still_being_judged(planner, monkeypatch):
    class Slow(Judge):
        async def decide(self, questions, *, text="", **kw):
            self.asked.append(text)
            await asyncio.sleep(0.15 if "Theo" in text else 0)
            return [Answer(name=q.name, kind=q.kind, probability=0.9 if "Theo" in text else 0.1) for q in questions]

    judge = Slow()
    monkeypatch.setattr(session_module, "get_decider", lambda *a, **k: judge)

    async def go():
        async with ws_client(Config(provider="fake", decider="local")) as (ws, s):
            await begin(ws, s, planner)
            await ws_send(ws, "input.text.final", text="actually search for Theo", app_name="Dia")
            while not judge.asked:
                await asyncio.sleep(0.01)
            await ws_send(ws, "input.text.final", text="I'll be there in a minute", app_name="Dia")
            await ws_until(ws, "task.updated", title="actually search for Theo", state="active")
    run(go())


# ------------------------------------------------------------------ the decision model stays awake
def test_the_local_decision_model_is_kept_awake(monkeypatch):
    judge = Judge(0.5)
    monkeypatch.setattr(session_module, "get_decider", lambda *a, **k: judge)
    monkeypatch.setattr(session_module, "DECIDER_AWAKE_S", 0.02)

    async def go():
        async with ws_client(Config(provider="fake", decider="systemone:http://127.0.0.1:8000")) as (_, s):
            await asyncio.sleep(0.2)
            assert len(judge.asked) >= 3
            awake = s._decider_awake
        await asyncio.sleep(0.05)
        assert awake.done()
        asked = len(judge.asked)
        await asyncio.sleep(0.08)
        assert len(judge.asked) == asked
    run(go())


def test_a_model_that_still_loads_is_asked_again(monkeypatch):
    judge = Judge(None)
    monkeypatch.setattr(session_module, "get_decider", lambda *a, **k: judge)
    monkeypatch.setattr(session_module, "DECIDER_RETRY_S", 0.02)

    async def go():
        async with ws_client(Config(provider="fake", decider="systemone:http://localhost:8000")):
            await asyncio.sleep(0.2)
            assert len(judge.asked) >= 3
    run(go())


@pytest.mark.parametrize("decider", ["local", "fake", "openai:gpt-6-luna", "systemone:https://example.com"])
def test_only_a_model_on_this_mac_is_kept_awake(monkeypatch, decider):
    judge = Judge(0.5)
    monkeypatch.setattr(session_module, "get_decider", lambda *a, **k: judge)
    monkeypatch.setattr(session_module, "DECIDER_AWAKE_S", 0.02)

    async def go():
        async with ws_client(Config(provider="fake", decider=decider)):
            await asyncio.sleep(0.08)
    run(go())
    assert judge.asked == []


def test_context_limits_optional_history_and_keeps_fresh_turn_inputs():
    detail = "fresh page feedback " + "page text " * 300
    context = build_context(
        task="current request", frame=frame(), turn=2, max_turns=6, held="none",
        confirmed=["old command " * 200, "press return"], feedback=[detail],
        notes=["oversized note " * 200, "current note"],
        transcript=["old speech " * 200, "current clarification"],
    )
    assert "Task: current request" in context and detail in context
    assert "current note" in context and "current clarification" in context and "press return" in context
    assert "oversized note" not in context and "old speech" not in context and "old command" not in context
