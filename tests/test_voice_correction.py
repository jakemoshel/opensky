import asyncio

import pytest

from skydrift.safety.gate import Verdict
from skydrift.server.dispatch import WireGate
from skydrift.types import Frame

from test_stop_barrier import barge, connected, nack
from test_wake_shortcuts import event


async def setup(monkeypatch, *, negotiated=True):
    s, sent = await connected(monkeypatch, advertised=negotiated)
    s.local = False  # exercise wire dispatch without a real computer
    s.mode, s.modes, s.consent = "drive", {"drive", "dry-run"}, True
    await event(s, "client.state", frontmost_app="Safari", frontmost_pid=23)
    await nack(s, "halt")
    return s, sent


def capture(s, *, display=4, seq=10, age=0, jpg=b"same"):
    return s.ring.push(Frame(jpg, 800, 600, s.clock.now() - age, meta={"display": display}), seq=seq)


async def submit(s, **kwargs):
    await event(s, "input.speech.correct", **{
        "text": "open Notes", "stop_id": "halt", "app_name": "Safari",
        "app_pid": 23, "display": 4, "frame_seq": 10, **kwargs,
    })


async def settle(s):
    for _ in range(50):
        if s._queued_utterance is None and s._active_utterance_step is None:
            return
        await asyncio.sleep(0)
    pytest.fail("utterance did not settle")


@pytest.mark.parametrize(("text", "verb"), [("open Notes", "open_app"), ("scroll up", "scroll")])
def test_negotiated_canonical_correction_is_literal_and_uses_fenced_wire_once(monkeypatch, text, verb):
    async def run():
        s, sent = await setup(monkeypatch)
        original = s.emit
        async def acknowledge(kind, **payload):
            if kind == "computer.commands":
                s.resolve(payload["cmds"][0]["cmd_id"], {"ok": True})
            return await original(kind, **payload)
        async def forbidden(*args, **kwargs):
            pytest.fail("correction must not use the ordinary planner")
        monkeypatch.setattr(s, "emit", acknowledge)
        monkeypatch.setattr(s, "start", forbidden)
        monkeypatch.setattr(s, "_as_meant", lambda *_: pytest.fail("correction text must remain literal"))
        s.fastpath.set_custom_words({"Notes": "Safari"})
        s.fastpath.preferences = {"scroll up": "scroll down"}
        try:
            capture(s, seq=11)
            await submit(s, text=text)
            await submit(s, text=text)  # reentrant retry before worker
            await settle(s)
            await submit(s, text=text)  # retry after result
            assert s.generation == 2
            assert dict(sent)["session.created"]["voice_correction_shortcut"] is True
            payload, = [d for kind, d in sent if kind == "computer.commands"]
            assert payload["action_generation"] == 2
            cmd, = payload["cmds"]
            assert cmd["line"] == ('open_app "Notes"' if verb == "open_app" else "scroll 400 300 0 -360")
            assert cmd["required_foreground_pid"] == s.bound_pid == 23
            assert any(kind == "computer.safety.started" for kind, _ in sent)
        finally:
            await s.close()
    asyncio.run(run())


@pytest.mark.parametrize("alter", [
    {"stop_id": "unacked"}, {"stop_id": True}, {"app_name": "Notes"}, {"app_pid": 24},
    {"app_pid": True}, {"app_pid": 0}, {"display": 5}, {"frame_seq": 11}, {"frame_seq": False},
    {"text": "open notes"}, {"text": "open Safari"}, {"text": "open Notes "},
    {"text": "open Notes then scroll down"}, {"text": "open_app Notes"}, {"text": "scroll up."},
])
def test_bad_or_mismatched_packets_do_not_advance_generation(monkeypatch, alter):
    async def run():
        s, sent = await setup(monkeypatch)
        try:
            capture(s)
            await submit(s, **alter)
            assert s.generation == 1 and s._queued_utterance is None
            assert "computer.commands" not in dict(sent)
        finally:
            await s.close()
    asyncio.run(run())


@pytest.mark.parametrize("case", ["legacy", "expired", "stale_ack", "unknown_pid", "newer_queued", "no_drive"])
def test_ineligible_correction_cannot_invalidate_new_work(monkeypatch, case):
    async def run():
        s, sent = await setup(monkeypatch, negotiated=case != "legacy")
        try:
            capture(s, age=2 if case == "expired" else 0)
            if case == "stale_ack":
                s.generation += 1
            elif case == "unknown_pid":
                await event(s, "client.state", frontmost_app="Safari", frontmost_pid=None)
            elif case == "newer_queued":
                s._queued_utterance = queued = {"text": "ordinary new request"}
            elif case == "no_drive":
                s.consent = False
            generation = s.generation
            await submit(s)
            assert s.generation == generation
            assert s._queued_utterance is (queued if case == "newer_queued" else None)
            assert "computer.commands" not in dict(sent)
            assert ("voice_correction_shortcut" in dict(sent)["session.created"]) is (case != "legacy")
        finally:
            await s.close()
    asyncio.run(run())


@pytest.mark.parametrize(("stage", "change"), [("safety", "pid"), ("confirm", "display"), ("wire", "stop")])
def test_context_change_at_async_boundary_fences_correction(monkeypatch, stage, change):
    async def run():
        s, sent = await setup(monkeypatch)
        capture(s)
        entered, released = asyncio.Event(), asyncio.Event()
        original = s.label
        async def wait():
            entered.set()
            await released.wait()
        async def gate(self, command, *, frame):
            if stage == "safety":
                await wait()
            if stage == "confirm":
                await self.ask(command, Verdict("confirm", "fixture"))
            return Verdict("allow", "fixture")
        async def label(value):
            if (stage, value) in (("confirm", "Waiting for you"), ("wire", "Working")):
                await wait()
            await original(value)
        monkeypatch.setattr(WireGate, "check", gate)
        monkeypatch.setattr(s, "label", label)
        try:
            await submit(s)
            await asyncio.wait_for(entered.wait(), 1)
            if change == "pid":
                await event(s, "client.state", frontmost_app="Safari", frontmost_pid=24)
            elif change == "display":
                capture(s, display=5, seq=11)
            else:
                await nack(s, "newer_stop")
            released.set()
            await settle(s)
            assert not [kind for kind, _ in sent if kind in ("computer.commands", "confirm.request")]
            assert not s._shortcut_wire_checks
        finally:
            released.set()
            await s.close()
    asyncio.run(run())


def test_ordinary_append_cannot_inject_worker_marker(monkeypatch):
    async def run():
        s, _ = await setup(monkeypatch)
        observed = []
        def rewrite(text):
            observed.append(text)
            return text
        async def no_action(*args, **kwargs):
            return []
        monkeypatch.setattr(s, "_as_meant", rewrite)
        monkeypatch.setattr(s, "_run_direct_commands", no_action)
        try:
            capture(s)
            await event(s, "input.text.append", text="open Notes", _voice_correction={"target": "Safari"})
            await settle(s)
            assert observed and set(observed) == {"open Notes"}
        finally:
            await s.close()
    asyncio.run(run())


@pytest.mark.parametrize("outcome", ["denied", "not_installed"])
def test_denial_or_app_not_installed_never_falls_back_or_replays(monkeypatch, outcome):
    from skydrift.server.dispatch import APP_NOT_INSTALLED

    async def run():
        s, sent = await setup(monkeypatch)
        original = s.emit
        async def acknowledge(kind, **payload):
            if kind == "computer.commands":
                s.resolve(payload["cmds"][0]["cmd_id"], {"ok": False, "error": APP_NOT_INSTALLED})
            return await original(kind, **payload)
        async def forbidden(*args, **kwargs):
            pytest.fail("a failed correction must not start an ordinary planner")
        async def deny(*args, **kwargs):
            return Verdict("deny", "fixture")
        monkeypatch.setattr(s, "emit", acknowledge)
        monkeypatch.setattr(s, "start", forbidden)
        if outcome == "denied":
            monkeypatch.setattr(WireGate, "check", deny)
        try:
            capture(s)
            await submit(s)
            await settle(s)
            await submit(s)
            assert len([d for kind, d in sent if kind == "computer.commands"]) == (outcome == "not_installed")
            assert dict(sent)["error"]["code"] == "command_failed"
            assert s.generation == 2
        finally:
            await s.close()
    asyncio.run(run())



def test_only_a_hard_stop_can_authorize_one_current_explained_correction(monkeypatch):
    async def run():
        s, sent = await setup(monkeypatch)
        try:
            capture(s)
            await barge(s, "redirect")
            await submit(s, stop_id="redirect")
            assert not any(kind == "error" or kind == "computer.commands" for kind, _ in sent)

            await nack(s, "hard")
            capture(s, age=2)
            await submit(s, stop_id="hard")
            capture(s, seq=11)
            await submit(s, stop_id="hard")  # cannot retry after the stale view clears
            errors = [row for kind, row in sent if kind == "error"]
            assert [row["code"] for row in errors] == ["correction_not_current"]
            assert all(kind != "computer.commands" for kind, _ in sent)
        finally:
            await s.close()

    asyncio.run(run())
