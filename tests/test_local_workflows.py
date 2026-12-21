import asyncio

import pytest

from skydrift.config import Config
from skydrift.server import session
from skydrift.workflow import compile_workflow, workflow_endpoint


def test_compiles_only_complete_prebuilt_sequences():
    commands = compile_workflow('open Notes, then type "first then second", then press cmd+s', "Finder")
    assert [cmd.verb for cmd in commands] == ["open_app", "type", "press"]
    assert commands[1].args["text"] == "first then second"
    assert [cmd.app for cmd in commands] == ["Notes", "Notes", "Notes"]
    assert not compile_workflow("open Notes then press cmd+return", "Finder")
    assert not compile_workflow("open Finder then select all then select all", "Finder")
    assert not compile_workflow("open Finder then scroll down", "Finder")
    assert workflow_endpoint("http://127.0.0.1:18045/") == "http://127.0.0.1:18045"
    assert not workflow_endpoint("https://external.example:18045")
    assert not workflow_endpoint("http://user:secret@localhost:18045")


@pytest.mark.parametrize(("picks", "executed", "handled"), [
    (['open_app "Notes"', "press cmd+a"], ['open_app "Notes"', "press cmd+a"], True),
    (["press cmd+a"], [], True),
    ([None], [], False),
    (None, ['type "abc"', "press cmd+a"], True),
    (['open_app "Notes"', None], ['open_app "Notes"'], True),
])
def test_workflow_cannot_skip_or_retry_steps(monkeypatch, picks, executed, handled):
    async def run():
        s = session.Session(Config(provider="none", decider="local", workflow_planner_url="http://127.0.0.1:18045" if picks is not None else ""))
        s.mode = "dry-run"
        events, dispatched = [], []
        answers = iter(picks or [])

        async def choose(_url, _request, state, confirmed, choices):
            assert confirmed == dispatched
            if dispatched:
                assert "Frontmost app: Notes" in state
            chosen = next(answers)
            assert chosen is None or chosen in choices
            return chosen

        async def step(commands, generation, **kwargs):
            assert generation == s.generation and kwargs["protect_confirmation"]
            raw = commands[0].raw
            dispatched.append(raw)
            return [raw + " (ok)"]

        async def emit(kind, **data):
            events.append((kind, data))
            return True

        monkeypatch.setattr(session, "select_workflow_command", choose)
        monkeypatch.setattr(s, "_run_direct_commands", step)
        monkeypatch.setattr(s, "emit", emit)
        try:
            if picks is None:
                await s._process_utterance(
                    {"text": 'type "abc" then select all', "app_name": "Finder",
                     "focused_is_text": True, "focused_is_address_bar": True, "explicit": True},
                    s.generation,
                )
            else:
                request = "open Notes then select all"
                assert await s._run_local_workflow(
                    request, s.generation, "Finder", compile_workflow(request, "Finder"),
                ) == handled
            assert dispatched == executed
        finally:
            await s.close()

    asyncio.run(run())


def test_open_ack_cannot_replace_frontmost_telemetry(monkeypatch):
    async def run():
        s = session.Session(Config(provider="none", decider="local"))
        s.mode = "drive"
        s.state.update(frontmost_app="Finder", frontmost_pid=123)
        dispatched = []

        async def step(commands, _generation, **kwargs):
            dispatched.append((commands[0].verb, kwargs["foreground_pid"]))
            assert kwargs["still_current"]()
            if commands[0].verb == "open_app":
                s.app_opened("Notes")
            return [commands[0].raw + " (ok)"]

        monkeypatch.setattr(s, "_run_direct_commands", step)
        try:
            request = "open Notes then select all"
            await s._run_local_workflow(request, s.generation, "Finder", compile_workflow(request, "Finder"))
            assert dispatched == [("open_app", None)]
            s.state.update(frontmost_app="Notes", frontmost_pid=456)
            request = "select all then copy"
            await s._run_local_workflow(request, s.generation, "Notes", compile_workflow(request, "Notes"))
            assert dispatched[-2:] == [("press", 456), ("press", 456)]
        finally:
            await s.close()

    asyncio.run(run())
