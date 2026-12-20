import asyncio
import json

import pytest

from skydrift.commands import parse_line
from skydrift.config import Config
from skydrift.safety.gate import Verdict
from skydrift.server.dispatch import WireGate, WireSink
from skydrift.server.session import Session


async def nack(s, stop_id, scope="escape"):
    await s.receive(json.dumps({"type": "computer.input.nack", "data": {"scope": scope, "stop_id": stop_id}}))


async def connected(monkeypatch, *, advertised=True):
    s = Session(Config(provider="ollama:test", decider="local"))
    sent = []

    async def emit(kind, **data):
        sent.append((kind, data))
        return True

    monkeypatch.setattr(s, "emit", emit)
    await s.create({"capabilities": ["stop_barrier"] if advertised else []})
    return s, sent


def test_delayed_commands_and_confirmations_keep_original_generation_through_label_await(monkeypatch):
    async def run():
        s, sent = await connected(monkeypatch)
        s.cmd_id = "old-command"
        gate, sink = WireGate(s, None), WireSink(s)
        command = parse_line('open_app "Notes"')
        delaying = {"Working": asyncio.Event(), "Waiting for you": asyncio.Event()}
        release = asyncio.Event()
        original_label = s.label

        async def delay(label):
            if label in delaying and not release.is_set():
                delaying[label].set()
                await release.wait()
            await original_label(label)

        monkeypatch.setattr(s, "label", delay)
        try:
            posting = asyncio.create_task(sink.post(command, None, {}))
            asking = asyncio.create_task(gate.ask(command, Verdict("confirm", "test")))
            await asyncio.wait_for(asyncio.gather(*(e.wait() for e in delaying.values())), 1)
            await nack(s, "halt_1")
            assert sent[-1] == ("computer.stop.ack", {"stop_id": "halt_1", "generation": 1})
            s.cmd_id = "new-command"
            release.set()
            result, approval = await asyncio.wait_for(asyncio.gather(posting, asking), 1)
            assert result.error == "cancelled" and approval is False
            assert not [kind for kind, _ in sent if kind in ("computer.commands", "confirm.request")]
        finally:
            release.set()
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("advertised", [True, False])
def test_only_negotiated_fresh_wire_payloads_carry_generation(monkeypatch, advertised):
    async def run():
        s, sent = await connected(monkeypatch, advertised=advertised)
        original_emit = s.emit

        async def answer(kind, **data):
            if kind == "computer.commands":
                s.resolve(data["cmds"][0]["cmd_id"], {"ok": True})
            if kind == "confirm.request":
                s.resolve(data["confirm_id"], True)
            return await original_emit(kind, **data)

        monkeypatch.setattr(s, "emit", answer)
        try:
            await nack(s, "halt_1")
            created = dict(sent)["session.created"]
            assert created.get("stop_barrier") is (True if advertised else None)
            assert ("computer.stop.ack" in dict(sent)) is advertised
            s.cmd_id = "fresh-command"
            command = parse_line('open_app "Notes"')
            gate, sink = WireGate(s, None), WireSink(s)
            # Capture the source command identifier, not a mutable value read
            # after the outbound label await.
            original_label = s.label

            async def replace_label_id(label):
                s.cmd_id = "unrelated"
                await original_label(label)

            monkeypatch.setattr(s, "label", replace_label_id)
            assert await gate.ask(command, Verdict("confirm", "test")) is True
            s.cmd_id = "fresh-command"
            assert (await sink.post(command, None, {})).error is None
            for kind in ("computer.commands", "confirm.request"):
                fields = dict(sent)[kind]
                if advertised:
                    assert fields["action_generation"] == 1
                else:
                    assert "action_generation" not in fields
            assert dict(sent)["confirm.request"]["cmd_id"] == "fresh-command"
            assert dict(sent)["computer.commands"]["cmds"][0]["cmd_id"] == "fresh-command"
        finally:
            await s.close()

    asyncio.run(run())


def test_stop_ack_waits_for_old_pending_requests_and_shutdown(monkeypatch):
    async def run():
        s, sent = await connected(monkeypatch)
        closed_live, release_live = asyncio.Event(), asyncio.Event()
        running, disposing_job, release_job = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def job():
            running.set()
            try:
                await asyncio.Future()
            finally:
                disposing_job.set()
                await release_job.wait()

        async def live_stop():
            closed_live.set()
            await release_live.wait()

        monkeypatch.setattr(s, "live_stop", live_stop)
        s.job = asyncio.create_task(job())
        await asyncio.wait_for(running.wait(), 1)
        posting = asyncio.create_task(s.request(
            "action", "computer.commands", 10, source_generation=s.generation,
            cmds=[{"cmd_id": "action", "line": "scroll 1 1 0 1", "mode": "dry-run"}],
        ))
        asking = asyncio.create_task(s.request(
            "confirmation", "confirm.request", 10, source_generation=s.generation, confirm_id="confirmation",
        ))
        await asyncio.sleep(0)
        assert s.pending["action"] and s.pending["confirmation"]
        stop = asyncio.create_task(nack(s, "halt_1"))
        try:
            await asyncio.wait_for(disposing_job.wait(), 1)
            results = await asyncio.wait_for(asyncio.gather(posting, asking, return_exceptions=True), 1)
            assert all(isinstance(outcome, asyncio.CancelledError) for outcome in results)
            assert not s.pending and not s._pending_action_generations
            assert "computer.stop.ack" not in dict(sent)
            release_job.set()
            await asyncio.wait_for(closed_live.wait(), 1)
            assert "computer.stop.ack" not in dict(sent)
            release_live.set()
            await asyncio.wait_for(stop, 1)
            assert dict(sent)["computer.stop.ack"] == {"stop_id": "halt_1", "generation": 1}
        finally:
            release_job.set()
            release_live.set()
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("bad_id", [None, "", True, "a" * 65, "not an id", "nonascii-é", {"id": "x"}])
def test_bad_stop_id_keeps_legacy_stop_but_never_emits_ack(monkeypatch, bad_id):
    async def run():
        s, sent = await connected(monkeypatch)
        try:
            await nack(s, bad_id)
            assert s.generation == 1
            assert "computer.stop.ack" not in dict(sent)
        finally:
            await s.close()

    asyncio.run(run())


def test_duplicate_stop_ack_does_not_cancel_or_retag_fresh_work(monkeypatch):
    async def run():
        s, sent = await connected(monkeypatch)
        try:
            await nack(s, "halt_1")
            s.generation += 1  # a newer accepted request
            s._queued_utterance = {"text": "Open Notes"}
            await nack(s, "halt_1")
            assert s.generation == 2 and s._queued_utterance == {"text": "Open Notes"}
            assert [d for kind, d in sent if kind == "computer.stop.ack"] == [
                {"stop_id": "halt_1", "generation": 1},
                {"stop_id": "halt_1", "generation": 1},
            ]
            await nack(s, "regular_interrupt", scope="user-input")
            assert s.generation == 3
            assert [d["stop_id"] for kind, d in sent if kind == "computer.stop.ack"] == ["halt_1", "halt_1"]
        finally:
            await s.close()

    asyncio.run(run())


async def barge(s, stop_id=None, *, deliberate=True, utterance_id=1):
    data = {"deliberate": deliberate, "utterance_id": utterance_id, "app_pid": 23, "app_name": "Safari", "display": 4}
    if stop_id is not None:
        data["stop_id"] = stop_id
    await s.receive(json.dumps({"type": "input.barge_in", "data": data}))


@pytest.mark.parametrize(("advertised", "deliberate", "stop_id"), [
    (True, False, "ignored_ambient_id"),
    (True, True, None),
    (False, True, "ignored_legacy_id"),
])
def test_ordinary_barge_in_without_a_negotiated_deliberate_barrier_is_unchanged(monkeypatch, advertised, deliberate, stop_id):
    async def run():
        s, sent = await connected(monkeypatch, advertised=advertised)
        s.state["frontmost_app"] = "Safari"
        try:
            await barge(s, stop_id, deliberate=deliberate)
            assert s._deliberate_preview is deliberate
            assert s._shortcut_speech.utterance_id == 1
            assert "computer.stop.ack" not in dict(sent)
        finally:
            await s.close()

    asyncio.run(run())


def test_barge_ack_is_after_pause_cleanup_and_arms_fresh_utterance(monkeypatch):
    async def run():
        s, sent = await connected(monkeypatch)
        s.state["frontmost_app"] = "Safari"
        began_stop, release_stop, resumed = asyncio.Event(), asyncio.Event(), asyncio.Event()
        original_stop, original_emit, original_live_stop = s.stop, s.emit, s.live_stop

        async def delayed_stop(*args, **kwargs):
            began_stop.set()
            await release_stop.wait()
            await original_stop(*args, **kwargs)

        async def emit(kind, **data):
            if kind == "computer.stop.ack":
                assert s.status == "Paused"
                assert s._shortcut_speech.utterance_id == 1
                assert s._shortcut_speech.generation == data["generation"]
            if kind == "computer.commands" and (cmd_id := data["cmds"][0]["cmd_id"]) != "old_command":
                s.resolve(cmd_id, {"ok": True})
            return await original_emit(kind, **data)

        async def no_live_stop():
            pytest.fail("Deliberate barge-in is a pause, not Escape")

        async def process_final(item, generation):
            assert item["text"] == "Open Notes" and item["addressed"] is True
            assert generation == s.generation and generation > 1
            s.cmd_id = "fresh"
            assert (await WireSink(s).post(parse_line('open_app "Notes"'), None, {})).error is None
            resumed.set()

        monkeypatch.setattr(s, "stop", delayed_stop)
        monkeypatch.setattr(s, "emit", emit)
        monkeypatch.setattr(s, "live_stop", no_live_stop)
        monkeypatch.setattr(s, "_process_utterance", process_final)
        request = asyncio.create_task(s.request(
            "old_command", "computer.commands", 10, source_generation=s.generation,
            cmds=[{"cmd_id": "old_command", "line": "scroll 1 1 0 1", "mode": "dry-run"}],
        ))
        await asyncio.sleep(0)
        fencing = asyncio.create_task(barge(s, "steer_1"))
        try:
            await asyncio.wait_for(began_stop.wait(), 1)
            assert "computer.stop.ack" not in dict(sent) and s._shortcut_speech is None
            assert isinstance((await asyncio.gather(request, return_exceptions=True))[0], asyncio.CancelledError)
            release_stop.set()
            await asyncio.wait_for(fencing, 1)
            assert dict(sent)["computer.stop.ack"] == {"stop_id": "steer_1", "generation": 1}

            await s.receive(json.dumps({"type": "input.text.final", "data": {
                "text": "Open Notes", "deliberate": True, "utterance_id": 1, "app_pid": 23,
            }}))
            await asyncio.wait_for(resumed.wait(), 1)
            assert dict(sent)["computer.commands"]["action_generation"] == s.generation
        finally:
            release_stop.set()
            monkeypatch.setattr(s, "live_stop", original_live_stop)
            await s.close()

    asyncio.run(run())


def test_duplicate_deliberate_barge_ack_does_not_stop_or_rearm(monkeypatch):
    async def run():
        s, sent = await connected(monkeypatch)
        s.state["frontmost_app"] = "Safari"
        try:
            await barge(s, "steer_1")
            await barge(s, "steer_2", utterance_id=2)
            await barge(s, "steer_1")
            assert s.generation == 2 and s._shortcut_speech.utterance_id == 2
            assert [data for kind, data in sent if kind == "computer.stop.ack"] == [
                {"stop_id": "steer_1", "generation": 1},
                {"stop_id": "steer_2", "generation": 2},
                {"stop_id": "steer_1", "generation": 1},
            ]
        finally:
            await s.close()

    asyncio.run(run())
