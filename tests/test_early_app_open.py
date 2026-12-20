import asyncio
import json

import pytest

from skydrift.config import Config
from skydrift.server import session
from skydrift.types import Frame


async def _event(s, kind, **data):
    await s.receive(json.dumps({"type": kind, "data": data}))


async def _drive_session():
    s = session.Session(Config(provider="ollama:test", decider="local", timing_gate_url="http://127.0.0.1:8001"))
    s.mode, s.modes, s.consent = "drive", {"dry-run", "drive"}, True
    s.state["frontmost_app"] = "Safari"
    await _event(s, "input.barge_in", deliberate=True)
    s.ring.push(Frame(b"initial screen", 640, 400, s.clock.now()))
    return s


async def _preview(s, text="Open Notes", **data):
    await _event(s, "input.text.preview", **{
        "text": text, "stable_prefix": text, "app_pid": 7, "gate_only": True, **data,
    })


@pytest.mark.parametrize("missing", [False, True])
def test_exact_app_open_uses_timing_without_ax_and_never_duplicates_the_final(monkeypatch, missing):
    async def run():
        s = await _drive_session()
        opened, finals = [], []

        async def no_ax():
            pytest.fail("An exact app open does not need the current app's AX tree")

        async def no_planner(*args, **kwargs):
            pytest.fail("A missing app must not start a speculative planner")

        async def timing(url, text, labels, app):
            assert (url, text, labels, app) == (
                "http://127.0.0.1:8001", "Open Notes", ["Notes", "Carry out the spoken request"], "Safari",
            )
            assert not opened
            return True

        async def direct(commands, generation, *, request, still_current=None):
            assert generation == s.generation
            assert request == "Open Notes"
            opened.extend((cmd.verb, cmd.args["app"]) for cmd in commands)
            suffix = f"error: {session.APP_NOT_INSTALLED}" if missing else "ok"
            return [f'open_app "Notes" ({suffix})']

        monkeypatch.setattr(s, "_fetch_ax_snapshot", no_ax)
        monkeypatch.setattr(s, "_timing_ready", timing)
        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "_process_utterance", no_planner)
        monkeypatch.setattr(s, "_hear", finals.append)
        try:
            await _preview(s)
            await asyncio.wait_for(s._timing_probe, 1)
            assert opened == [("open_app", "Notes")]
            assert finals == []
            await _event(s, "input.text.final", text="Open Notes.", app_pid=7, deliberate=True)
            if s._judging:
                await asyncio.gather(*s._judging)
            assert opened == [("open_app", "Notes")]
            assert [d["text"] for d in finals] == (["Open Notes."] if missing else [])
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("changed", ["timing rejected", "frame", "app", "consent", "partial", "cancel", "final"])
def test_exact_app_open_waits_for_timing_and_drops_stale_or_cancelled_work(monkeypatch, changed):
    async def run():
        s = await _drive_session()
        ready_started, release = asyncio.Event(), asyncio.Event()
        finals = []

        async def timing(*args):
            ready_started.set()
            await release.wait()
            return changed != "timing rejected"

        async def direct(*args, **kwargs):
            pytest.fail("A stale, cancelled, or rejected app open must not dispatch")

        monkeypatch.setattr(s, "_timing_ready", timing)
        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "_hear", finals.append)
        try:
            await _preview(s)
            await asyncio.wait_for(ready_started.wait(), 1)
            probe = s._timing_probe
            match changed:
                case "frame":
                    s.ring.push(Frame(b"changed screen", 640, 400, s.clock.now()))
                case "app":
                    s.state["frontmost_app"] = "Calculator"
                case "consent":
                    s.consent = False
                case "partial":
                    await _preview(s, "Open Notes for tomorrow", stable_prefix="Open Notes")
                case "cancel":
                    await _event(s, "input.text.preview", text="")
                case "final":
                    await _event(s, "input.text.final", text="Open Notes", app_pid=7, deliberate=True)
            release.set()
            results = await asyncio.gather(probe, return_exceptions=True)
            assert results == [[]] or isinstance(results[0], asyncio.CancelledError)
            assert len(finals) == (1 if changed == "final" else 0)
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(("text", "context"), [
    ("Open Notes and type hello", {}),
    ("Open Inbox", {}),
    ("Open https://example.com", {}),
    ("Open Calculator", {"focused_is_text": True}),
    ("Open Finder", {"selected_text": "some text"}),
    ("Open Notes", {"focused_role": "AXSecureTextField"}),
])
def test_other_contexts_are_not_eligible_for_exact_early_open(text, context):
    async def run():
        s = await _drive_session()
        try:
            assert s._early_open_app(text, context) is None
        finally:
            await s.close()

    asyncio.run(run())


def test_ready_app_open_is_still_denied_by_normal_wire_gate(monkeypatch):
    from skydrift.safety.gate import Verdict

    async def run():
        s = await _drive_session()
        checked, finals = [], []

        async def ready(*args):
            return True

        async def deny(gate, command, *, frame):
            checked.append((command.verb, gate.request, frame))
            return Verdict("deny", "test rule")

        async def must_not_dispatch(*args, **kwargs):
            pytest.fail("A timing model cannot override the WireGate")

        monkeypatch.setattr(s, "_timing_ready", ready)
        monkeypatch.setattr(session.WireGate, "check", deny)
        monkeypatch.setattr(session.WireSink, "execute", must_not_dispatch)
        monkeypatch.setattr(s, "_hear", finals.append)
        try:
            await _preview(s)
            outcomes = await asyncio.wait_for(s._timing_probe, 1)
            assert checked == [("open_app", "Open Notes", s.ring.newest())]
            assert outcomes[-1].endswith("(denied: test rule)")
            await _event(s, "input.text.final", text="Open Notes", app_pid=7, deliberate=True)
            if s._judging:
                await asyncio.gather(*s._judging)
            assert finals == []  # the final doesn't retry a denied action
        finally:
            await s.close()

    asyncio.run(run())


def test_only_the_first_clause_dispatches_while_speaking(monkeypatch):
    async def run():
        s = await _drive_session()
        opened, finals = [], []
        before_launch = s.ring.newest()

        async def ready(*args):
            return True

        async def direct(commands, generation, *, request, still_current=None):
            opened.extend(c.raw for c in commands)
            s.app_opened("Notes")
            s.launch_context = (generation, "Notes", before_launch)
            return ['open_app "Notes" (ok)']

        def hear(data):
            finals.append(data)
            s.generation += 1

        monkeypatch.setattr(s, "_timing_ready", ready)
        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "_hear", hear)
        try:
            await _preview(s, "Open Notes and then read", stable_prefix="Open Notes and then")
            await asyncio.wait_for(s._timing_probe, 1)
            assert opened == ['open_app "Notes"'] and finals == []
            await _event(s, "input.text.final", text="Open Notes and then read the title",
                         app_pid=7, app_name="Safari", deliberate=True)
            if s._judging:
                await asyncio.gather(*s._judging)
            assert opened == ['open_app "Notes"']
            assert finals == [{"text": "read the title", "app_name": "Notes", "deliberate": True}]
            assert s.launch_context == (s.generation, "Notes", before_launch)
        finally:
            await s.close()

    asyncio.run(run())


def test_spoken_stop_cancels_dispatched_app_open_without_treating_it_as_a_correction(monkeypatch):
    async def run():
        s = await _drive_session()
        dispatched, cancelled = asyncio.Event(), asyncio.Event()
        spoken = []

        async def ready(*args):
            return True

        async def direct(*args, **kwargs):
            dispatched.set()
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        async def emit(kind, **data):
            if kind == "say":
                spoken.append(data["text"])
            return True

        monkeypatch.setattr(s, "_timing_ready", ready)
        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "emit", emit)
        try:
            await _preview(s)
            await asyncio.wait_for(dispatched.wait(), 1)
            s._typed_into = ("Safari", s.clock.now())
            await _event(s, "input.text.final", text="Stop.", app_pid=7, deliberate=True)
            await asyncio.wait_for(cancelled.wait(), 1)
            assert spoken == [] and s._typed_into is None and s.status == "Listening"
        finally:
            await s.close()

    asyncio.run(run())


def test_final_remainder_waits_for_new_window_and_reuses_fresh_ax_snapshot(monkeypatch):
    async def run():
        s = await _drive_session()
        before_launch = s.ring.newest()
        s.opened_app = "Notes"
        s.launch_context = (s.generation, "Notes", before_launch)
        s.capabilities.add("ax.query")
        order = []

        async def wait_for_view(s_):
            assert s_ is s
            order.append("window")
            s.state["frontmost_app"] = "Notes"
            s.ring.push(Frame(b"Notes arrived", 640, 400, s.clock.now()))

        async def ax(timeout):
            order.append("fresh AX")
            return {"elements": []}

        async def execute(commands, gen, *, request):
            assert request == "scroll down" and gen == s.generation
            assert commands[0].verb == "scroll"
            order.append("dispatch")
            return ["scroll (ok)"]

        monkeypatch.setattr(session, "wait_for_launch_view", wait_for_view)
        monkeypatch.setattr(s, "ax_query_raw", ax)
        monkeypatch.setattr(s, "_run_direct_commands", execute)
        try:
            await s._process_utterance({"text": "scroll down", "app_name": "Notes", "addressed": True}, s.generation)
            assert order == ["window", "fresh AX", "dispatch"]
        finally:
            await s.close()

    asyncio.run(run())
