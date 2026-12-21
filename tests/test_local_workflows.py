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


@pytest.mark.parametrize("copy_ok", [True, False])
def test_compiled_transfer_runs_without_pilot_and_stops_on_failed_copy(monkeypatch, copy_ok):
    async def run():
        s = session.Session(Config(provider="none", decider="local", pilot_url="http://127.0.0.1:18045"))
        s.mode = "dry-run"
        dispatched = []

        async def step(commands, generation, **kwargs):
            assert generation == s.generation and kwargs["protect_confirmation"]
            raw = commands[0].raw
            dispatched.append(raw)
            return [raw + (" (error: copy_not_observed)" if raw == "press cmd+c" and not copy_ok else " (ok)")]

        monkeypatch.setattr(s, "_run_direct_commands", step)
        try:
            await s._process_utterance(
                {"text": "press cmd+c then open Notes then press cmd+v", "app_name": "Finder",
                 "focused_is_text": True, "focused_is_address_bar": True, "explicit": True},
                s.generation,
            )
            assert dispatched == (['press cmd+c', 'open_app "Notes"', 'press cmd+v'] if copy_ok else ['press cmd+c'])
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
            await s._run_local_workflow(request, s.generation, compile_workflow(request, "Finder"))
            assert dispatched == [("open_app", None)]
            s.state.update(frontmost_app="Notes", frontmost_pid=456)
            request = "select all then copy"
            await s._run_local_workflow(request, s.generation, compile_workflow(request, "Notes"))
            assert dispatched[-2:] == [("press", 456), ("press", 456)]
        finally:
            await s.close()

    asyncio.run(run())


def test_literal_say_routes_to_dictation_only_in_focused_field():
    from skydrift.router import route_utterance

    async def run():
        for app in ("Notes", "Claude"):
            decision = await route_utterance("say hello there", focused_is_text=True, app_name=app)
            assert (decision.mode, decision.text) == ("dictate", "hello there")
        decision = await route_utterance("say hello there", focused_is_text=False, app_name="Notes", explicit=True)
        assert decision.mode != "dictate"
        decision = await route_utterance("say hello and press enter", focused_is_text=True, app_name="Notes")
        assert (decision.mode, decision.text) == ("dictate", "hello and press enter")
        decision = await route_utterance("Say I can do Friday but ask what time", focused_is_text=True, app_name="Claude")
        assert (decision.mode, decision.text) == ("dictate", "I can do Friday but ask what time")

    asyncio.run(run())


@pytest.mark.parametrize("approved", [True, False, None])
@pytest.mark.parametrize("guarded", [True, False])
def test_literal_say_uses_no_planner_and_gates_return(monkeypatch, approved, guarded):
    async def run():
        s = session.Session(Config(provider="none", decider="local"))
        s.mode = "drive" if guarded else "dry-run"
        if guarded:
            s.capabilities = {"guarded_draft"}
        dispatched = []
        draft = []

        async def step(commands, generation, **kwargs):
            dispatched.extend(commands)
            draft.append(kwargs.get("draft_id"))
            return [command.raw + " (ok)" for command in commands]

        def no_planner(*args, **kwargs):
            raise AssertionError("literal say must not start a planner")

        async def confirm(_key, kind, _timeout, **kwargs):
            assert kind == "confirm.request" and kwargs["summary"] == "Should I send it?"
            assert kwargs["manual_required"] is True
            return approved

        monkeypatch.setattr(s, "request", confirm)
        monkeypatch.setattr(s, "_run_direct_commands", step)
        monkeypatch.setattr(s, "_start_brain", no_planner, raising=False)
        try:
            await s._process_utterance({"text": "say hello there", "focused_is_text": True,
                                        "app_name": "Claude", "app_pid": 42, "explicit": True}, s.generation)
            assert dispatched[0].verb == "type" and dispatched[0].args["text"] == "hello there"
            if guarded:
                assert draft[0]
            if guarded and approved is True:
                assert [c.verb for c in dispatched] == ["type", "press"]
                assert dispatched[1].args["keys"] == ["return"] and draft[0] == draft[1]
            else:
                assert len(dispatched) == 1
        finally:
            await s.close()

    asyncio.run(run())
