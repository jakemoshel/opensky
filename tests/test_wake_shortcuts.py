import asyncio
import json

import pytest

from skydrift.config import Config
from skydrift.server import session
from skydrift.server.planner_policy import PlannerPolicy
from skydrift.types import Frame


async def event(s, kind, **data):
    await s.receive(json.dumps({"type": kind, "data": data}))


async def start(s, *, utterance_id=1, pid=23, display=4, deliberate=False):
    await event(s, "input.barge_in", deliberate=deliberate, utterance_id=utterance_id,
                app_pid=pid, display=display, app_name="Safari")


async def preview(s, text="Hey OpenSkyDrive, open Notes", **values):
    await event(s, "input.text.preview", **{
        "text": text, "stable_prefix": text, "gate_only": True, "wake_only": True,
        "utterance_id": 1, "app_pid": 23, **values,
    })


async def final(s, text="Hey Open Sky Drive, open Notes.", **values):
    await event(s, "input.text.final", **{"text": text, "utterance_id": 1, "app_pid": 23, **values})
    if s._judging:
        await asyncio.gather(*s._judging)


def frame(s, *, display=4, jpg=b"current display"):
    return s.ring.push(Frame(jpg, 800, 600, s.clock.now(), meta={"display": display}))


def drive_session(monkeypatch, *, decider="local"):
    s = session.Session(Config(provider="ollama:test", decider=decider))
    s.mode, s.modes, s.consent = "drive", {"dry-run", "drive"}, True
    s.state["frontmost_app"] = "Safari"

    async def unexpected(*args, **kwargs):
        pytest.fail("A wake preview must not use a generic planner or timing model")

    monkeypatch.setattr(s, "_plan_speech", unexpected)
    monkeypatch.setattr(s, "_process_utterance", unexpected)
    monkeypatch.setattr(s, "_timing_ready", unexpected)
    return s


@pytest.mark.parametrize(("text", "final_text", "expected"), [
    ("Hey OpenSkyDiver, open Notes", "Hey Open Sky Drive, open Notes.", ("open_app", {"app": "Notes"}, "")),
    ("Hi Skydrift, scroll down", "Hi Skydrift: scroll down.", ("scroll", {"x": 400, "y": 300, "dx": 0, "dy": 360}, "window")),
    ("Okay OpenSkyDrive: scroll up", "Okay OpenSkyDrive: scroll up.", ("scroll", {"x": 400, "y": 300, "dx": 0, "dy": -360}, "window")),
])
def test_exact_wake_shortcut_dispatches_once_and_duplicate_final_ids_are_consumed(monkeypatch, text, final_text, expected):
    async def run():
        s = drive_session(monkeypatch)
        actions, finals = [], []
        monkeypatch.setattr(s, "_hear", finals.append)

        async def execute(commands, generation, *, request, still_current=None):
            assert generation == s.generation and s.bound_pid == 23 and s.bound_app == "Safari"
            actions.extend((cmd.verb, cmd.args, cmd.anchor) for cmd in commands)
            return [commands[0].raw + " (ok)"]

        monkeypatch.setattr(s, "_run_direct_commands", execute)
        try:
            await start(s)
            frame(s)
            await preview(s, text)
            await asyncio.wait_for(s._shortcut_probe, 1)
            assert actions == [expected] and finals == []
            await final(s, final_text, utterance_id=0)  # late previous utterance
            assert finals == []
            await final(s, final_text)
            await final(s, final_text)
            assert actions == [expected] and finals == []
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(("text", "values"), [
    ("open Notes", {}),
    ("Hey Mac, open Notes", {}),
    ("I just said Hey OpenSkyDrive, open Notes", {}),
    ("Hey OpenSkyDrive, open a note", {}),
    ("Hey OpenSkyDrive, open GitHub", {}),
    ("Hey OpenSkyDrive, open Notes and delete this", {}),
    ("Hey OpenSkyDrive, scroll down a little", {}),
    ("Hey OpenSkyDrive, don't open Notes", {}),
    ("Hey OpenSkyDrive, open Notes", {"stable_prefix": "Hey OpenSkyDrive, open"}),
    ("Hey OpenSkyDrive, open Notes", {"app_pid": 24}),
    ("Hey OpenSkyDrive, open Notes", {"utterance_id": 2}),
    ("Hey OpenSkyDrive, open Notes", {"focused_role": "AXSecureTextField"}),
    ("Hey OpenSkyDrive, open Notes", {"focused_is_text": True}),
    ("Hey OpenSkyDrive, open Notes", {"selected_text": "don't inspect"}),
])
def test_wake_preview_requires_explicit_current_complete_safe_shortcut(monkeypatch, text, values):
    async def run():
        s = drive_session(monkeypatch)
        try:
            await start(s)
            frame(s)
            await preview(s, text, **values)
            assert s._shortcut_probe is None and s._speech_plan is None and s._early_action is None
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("changed", ["display", "program", "consent", "stopped", "revision", "final"])
def test_pending_wake_waits_for_a_current_display_and_loses_to_stop_revision_or_final(monkeypatch, changed):
    async def run():
        s = drive_session(monkeypatch)
        started, release = asyncio.Event(), asyncio.Event()
        called, finals = [], []

        async def wait_for_frame(*args):
            started.set()
            try:
                await release.wait()
            except asyncio.CancelledError:
                await release.wait()
            return s.ring.newest()

        async def execute(*args, **kwargs):
            called.append(args)
            return []

        monkeypatch.setattr(s.ring, "wait_for", wait_for_frame)
        monkeypatch.setattr(s, "_run_direct_commands", execute)
        monkeypatch.setattr(s, "_hear", finals.append)
        try:
            await start(s)
            frame(s, display=5)
            await preview(s)
            await asyncio.wait_for(started.wait(), 1)
            probe = s._shortcut_probe
            match changed:
                case "display":
                    frame(s, display=5)
                case "program":
                    s.state["frontmost_app"] = "Calendar"
                    frame(s)
                case "consent":
                    s.consent = False
                    frame(s)
                case "stopped":
                    await event(s, "computer.input.nack", scope="escape")
                    await final(s)  # late final must not restart work after Stop
                    frame(s)
                case "revision":
                    await preview(s, "Hey OpenSkyDrive, don't open Notes")
                    frame(s)
                case "final":
                    await final(s)
                    frame(s)
            release.set()
            await asyncio.gather(probe, return_exceptions=True)
            assert called == []
            assert len(finals) == (1 if changed == "final" else 0)
        finally:
            release.set()
            await s.close()

    asyncio.run(run())


def test_changed_wake_final_does_not_replay_the_early_open(monkeypatch):
    async def run():
        s = drive_session(monkeypatch)
        spoken, finals = [], []

        async def dispatch(*args, **kwargs):
            return ['open_app "Notes" (ok)']

        async def emit(kind, **data):
            if kind == "say":
                spoken.append(data["text"])
            return True

        monkeypatch.setattr(s, "_run_direct_commands", dispatch)
        monkeypatch.setattr(s, "_hear", finals.append)
        monkeypatch.setattr(s, "emit", emit)
        try:
            await start(s)
            frame(s)
            await preview(s)
            await asyncio.wait_for(s._shortcut_probe, 1)
            await final(s, "Hey OpenSkyDrive, open Calendar")
            assert finals == [] and spoken == ["The request changed after I started. Say the remaining step again."]
        finally:
            await s.close()

    asyncio.run(run())


def test_handshake_advertises_bounded_wake_preview(monkeypatch):
    async def run():
        s = session.Session(Config(provider="ollama:test", decider="local"))
        events = []

        async def emit(event, **values):
            events.append((event, values))
            return True

        monkeypatch.setattr(s, "emit", emit)
        try:
            await s.create({})
            assert dict(events)["session.created"]["wake_shortcut_preview"] is True
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("change", ["frame", "foreground", "stop"])
def test_wake_rechecks_target_after_wire_gate_yields(monkeypatch, change):
    from skydrift.safety.gate import Verdict

    async def run():
        s = drive_session(monkeypatch)
        before_gate, release = asyncio.Event(), asyncio.Event()

        async def delayed_allow(gate, command, *, frame):
            before_gate.set()
            try:
                await release.wait()
            except asyncio.CancelledError:
                await release.wait()  # older permission result, delivered after cancellation
            return Verdict("allow", "test rule")

        async def must_not_dispatch(*args, **kwargs):
            pytest.fail("A late safety result cannot send input into an obsolete view")

        monkeypatch.setattr(session.WireGate, "check", delayed_allow)
        monkeypatch.setattr(session.WireSink, "execute", must_not_dispatch)
        try:
            await start(s)
            frame(s)
            await preview(s, "Hey OpenSkyDrive, scroll down")
            probe = s._shortcut_probe
            await asyncio.wait_for(before_gate.wait(), 1)
            match change:
                case "frame":
                    frame(s, jpg=b"replacement screen")
                case "foreground":
                    s.state["frontmost_app"] = "Calendar"
                case "stop":
                    await event(s, "computer.input.nack", scope="escape")
            release.set()
            assert await asyncio.wait_for(probe, 1) == []
        finally:
            release.set()
            await s.close()

    asyncio.run(run())


def test_missed_preview_normalizes_confirmed_wake_to_standard_final_route(monkeypatch):
    async def run():
        s = drive_session(monkeypatch)
        seen = []
        monkeypatch.setattr(s, "_hear", seen.append)
        try:
            await start(s)
            await final(s, "Hi Skydrift, scroll down")
            assert seen[0]["text"] == "Hey OpenSkyDiver, scroll down"
        finally:
            await s.close()

    asyncio.run(run())


def test_arming_without_a_shortcut_does_not_drop_an_ordinary_final_when_more_speech_starts(monkeypatch):
    async def run():
        s = drive_session(monkeypatch)
        seen = []
        monkeypatch.setattr(s, "_hear", seen.append)
        try:
            await start(s, utterance_id=1)
            await start(s, utterance_id=2)
            await final(s, "Show my notes", utterance_id=1)
            assert seen[0]["text"] == "Show my notes"
            assert s._shortcut_speech.utterance_id == 2
        finally:
            await s.close()

    asyncio.run(run())


async def held_preview(s, text="Open Notes", **values):
    await event(s, "input.text.preview", **{
        "text": text, "stable_prefix": text, "gate_only": True, "shortcut_only": True,
        "utterance_id": 1, "app_pid": 23, **values,
    })


@pytest.mark.parametrize(("command", "verb", "resolved_app"), [
    ("open Notes", "open_app", None), ("scroll up", "scroll", None),
    ("go to my Notes", "open_app", "Notes"),
    ("open my Google Chrome", "open_app", "Google Chrome"),
    ("switch to Chrome", "open_app", "Chrome"),
])
def test_held_shortcut_requires_no_wake_or_model_and_executes_once(monkeypatch, command, verb, resolved_app):
    async def run():
        s = drive_session(monkeypatch)
        if resolved_app:
            s.planner_policy = PlannerPolicy(s.cfg.provider)
        sent, fallback = [], []

        async def execute(commands, gen, **kwargs):
            if resolved_app:
                assert commands[0].args == {"app": resolved_app}
            sent.extend(c.verb for c in commands)
            return [commands[0].raw + " (ok)"]

        monkeypatch.setattr(s, "_run_direct_commands", execute)
        monkeypatch.setattr(s, "_hear", fallback.append)
        try:
            await start(s, deliberate=True)
            frame(s)
            if resolved_app:
                await held_preview(s, command, resolved_app="Finder")
                assert s._shortcut_probe is None
            await held_preview(s, command, resolved_app=resolved_app)
            await asyncio.wait_for(s._shortcut_probe, 1)
            await final(s, command, deliberate=True)
            await final(s, command, deliberate=True)
            assert sent == [verb] and fallback == []
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(("deliberate", "text", "values"), [
    (False, "Open Notes", {}),
    (True, "Hey OpenSkyDrive, open Notes", {}),
    (True, "Open Notes, then scroll down", {}),
    (True, "Open Notes", {"stable_prefix": "Open"}),
    (True, "Open Notes", {"focused_role": "AXSecureTextField"}),
    (True, "Open Notes", {"wake_only": True}),
])
def test_held_shortcut_refuses_wrong_mode_partial_or_unsafe_context(monkeypatch, deliberate, text, values):
    async def run():
        s = drive_session(monkeypatch)
        try:
            await start(s, deliberate=deliberate)
            frame(s)
            await held_preview(s, text, **values)
            assert s._shortcut_probe is None and s._speech_plan is None
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("deliberate", [False, True])
def test_openskydrive_own_window_cannot_arm_a_shortcut(monkeypatch, deliberate):
    async def run():
        s = drive_session(monkeypatch)
        s.state["frontmost_app"] = "OpenSkyDrive"
        try:
            await event(s, "input.barge_in", deliberate=deliberate, utterance_id=1, display=4,
                        app_pid=23, app_name="OpenSkyDrive")
            assert s._shortcut_speech is None
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("command", ["open Notes", "scroll down"])
@pytest.mark.parametrize("invalidate", ["during gate", "before wire"])
def test_exact_final_falls_back_once_after_known_unsent_shortcut(monkeypatch, command, invalidate):
    from skydrift.safety.gate import Verdict

    async def run():
        s = drive_session(monkeypatch)
        s.local = False
        fallback, attempted = [], []
        monkeypatch.setattr(s, "_hear", fallback.append)

        async def prepare_gate(*args, **kwargs):
            if invalidate == "during gate":
                await held_preview(s, " ", shortcut_invalidated=True)
            return Verdict("allow", "fixture")

        async def emit(kind, **kwargs):
            if invalidate == "before wire" and kind == "computer.label.updated" and kwargs["label"] == "Working":
                # WireSink has already passed the earlier safety fence, but it
                # hasn't attempted to send computer.commands yet.
                await held_preview(s, " ", shortcut_invalidated=True)
            if kind == "computer.commands":
                attempted.append(kwargs)
            return True

        monkeypatch.setattr(session.WireGate, "check", prepare_gate)
        monkeypatch.setattr(s, "emit", emit)
        try:
            await start(s, deliberate=True)
            frame(s)
            await held_preview(s, command)
            assert await asyncio.wait_for(s._shortcut_probe, 1) == []
            await final(s, command, deliberate=True)
            await final(s, command, deliberate=True)
            assert attempted == [] and [d["text"] for d in fallback] == [command]
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("outcomes", [
    ["scroll (denied: test)"], ["scroll (error: no acknowledgement)"], ["scroll (ok)"], RuntimeError("uncertain"),
])
def test_known_or_possibly_sent_shortcut_never_replays_on_final(monkeypatch, outcomes):
    async def run():
        s = drive_session(monkeypatch)
        fallback = []
        monkeypatch.setattr(s, "_hear", fallback.append)

        async def execute(*args, **kwargs):
            if isinstance(outcomes, Exception):
                raise outcomes
            return outcomes

        monkeypatch.setattr(s, "_run_direct_commands", execute)
        try:
            await start(s, deliberate=True)
            frame(s)
            await held_preview(s, "scroll down")
            await asyncio.gather(s._shortcut_probe, return_exceptions=True)
            await held_preview(s, " ", shortcut_invalidated=True)
            await final(s, "scroll down", deliberate=True)
            assert fallback == []
        finally:
            await s.close()

    asyncio.run(run())


def test_successful_held_scroll_consumes_only_the_first_clause(monkeypatch):
    async def run():
        s = drive_session(monkeypatch)
        first, remaining = [], []
        monkeypatch.setattr(s, "_hear", remaining.append)

        async def execute(commands, gen, **kwargs):
            first.extend(c.verb for c in commands)
            return ["scroll (ok)"]

        monkeypatch.setattr(s, "_run_direct_commands", execute)
        try:
            await start(s, deliberate=True)
            frame(s)
            await held_preview(s, "scroll down")
            await asyncio.wait_for(s._shortcut_probe, 1)
            await final(s, "scroll down and then read the title", deliberate=True)
            assert first == ["scroll"] and [d["text"] for d in remaining] == ["read the title"]
        finally:
            await s.close()

    asyncio.run(run())


def test_held_shortcut_cancels_an_older_generic_speculative_stream(monkeypatch):
    async def run():
        s = drive_session(monkeypatch)
        started, cancelled = asyncio.Event(), asyncio.Event()

        async def plan(*args):
            started.set()
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        async def execute(commands, gen, **kwargs):
            return [commands[0].raw + " (ok)"]

        monkeypatch.setattr(s, "_plan_speech", plan)
        monkeypatch.setattr(s, "_run_direct_commands", execute)
        try:
            await start(s, deliberate=True)
            frame(s)
            await event(s, "input.text.preview", text="Open", app_pid=23)
            await asyncio.wait_for(started.wait(), 1)
            await held_preview(s)
            await asyncio.wait_for(cancelled.wait(), 1)
            assert await asyncio.wait_for(s._shortcut_probe, 1) == ['open_app "Notes" (ok)']
            assert s._speech_plan is None
        finally:
            await s.close()

    asyncio.run(run())


def test_invalidation_after_wire_send_keeps_ledger_until_ack(monkeypatch):
    from skydrift.safety.gate import Verdict

    async def run():
        s = drive_session(monkeypatch)
        s.local = False
        posted, release = asyncio.Event(), asyncio.Event()
        fallback = []
        monkeypatch.setattr(s, "_hear", fallback.append)

        async def allow(*args, **kwargs):
            return Verdict("allow", "fixture")

        async def emit(kind, **data):
            if kind == "computer.commands":
                cmd_id = data["cmds"][0]["cmd_id"]
                posted.set()
                await release.wait()
                s.resolve(cmd_id, {"ok": True})
            return True

        monkeypatch.setattr(session.WireGate, "check", allow)
        monkeypatch.setattr(s, "emit", emit)
        try:
            await start(s, deliberate=True)
            frame(s)
            await held_preview(s, "scroll down")
            await asyncio.wait_for(posted.wait(), 1)
            await held_preview(s, " ", shortcut_invalidated=True)
            assert s._early_action is not None
            release.set()
            await final(s, "scroll down", deliberate=True)
            assert fallback == []
        finally:
            release.set()
            await s.close()

    asyncio.run(run())
