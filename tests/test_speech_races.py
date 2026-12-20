import asyncio
import json

import pytest

from skydrift.config import Config
from skydrift.server import session
from skydrift.types import Frame


async def event(s, kind, *, event_id=None, **data):
    await s.receive(json.dumps({"type": kind, "id": event_id, "data": data}))


async def start_speaking(s):
    await event(s, "input.barge_in", deliberate=True)
    s.ring.push(Frame(b"current view", 640, 400, s.clock.now(), meta={"display": 1}))


async def preview(s, text="Explain the title", *, pid=7):
    await event(s, "input.text.preview", text=text, stable_prefix=text, app_pid=pid, gate_only=True)


@pytest.mark.parametrize("change", ["negative", "frame", "geometry", "stop", "pid"])
def test_late_timing_result_does_not_route_obsolete_speech(monkeypatch, change):
    async def run():
        s = session.Session(Config(provider="ollama:test", decider="local", timing_gate_url="http://127.0.0.1:8001"))
        await start_speaking(s)
        started, release, cancelled = asyncio.Event(), asyncio.Event(), asyncio.Event()
        routed, count = [], 0

        async def timing(*args):
            nonlocal count
            count += 1
            if count > 1:
                return False  # the replacement has not been judged ready
            started.set()
            try:
                await release.wait()
            except asyncio.CancelledError:
                cancelled.set()
                await release.wait()  # adapter delivers a late ready despite cancellation
            return True

        async def route(item, generation):
            routed.append((item, generation))

        monkeypatch.setattr(s, "_timing_ready", timing)
        monkeypatch.setattr(s, "_process_utterance", route)
        try:
            await preview(s)
            old_probe = s._timing_probe
            await asyncio.wait_for(started.wait(), 1)
            match change:
                case "negative":
                    await preview(s, "Don't explain the title")
                case "frame":
                    s.ring.push(Frame(b"different view", 640, 400, s.clock.now(), meta={"display": 1}))
                case "geometry":
                    # The metadata event updates this Frame in place.
                    await event(s, "media.frame.meta", seq=s.ring.newest().seq, display=2)
                case "stop":
                    await event(s, "computer.input.nack", scope="escape")
                    await asyncio.wait_for(cancelled.wait(), 1)
                    # A later utterance can have identical words and source PID.
                    await start_speaking(s)
                    await preview(s)
                case "pid":
                    await preview(s, pid=8)
                    await asyncio.wait_for(cancelled.wait(), 1)
            if s._timing_probe is not old_probe:
                await asyncio.wait_for(s._timing_probe, 1)
            release.set()
            await asyncio.wait_for(old_probe, 1)
            assert routed == []
        finally:
            release.set()
            await s.close()

    asyncio.run(run())


def test_duplicate_final_event_envelope_is_ignored_but_identical_words_in_a_new_event_run(monkeypatch):
    async def run():
        s = session.Session(Config(decider="local"))
        routed = []
        monkeypatch.setattr(s, "_hear", routed.append)
        try:
            for event_id in ("original", "original", "next"):
                await event(s, "input.text.final", event_id=event_id, text="Open Notes", app_pid=7, deliberate=True)
            assert len(routed) == 2
        finally:
            await s.close()

    asyncio.run(run())


def test_late_provider_chunk_after_stop_does_not_reinstall_speech_preview(monkeypatch):
    async def run():
        s = session.Session(Config(provider="ollama:test", decider="local"))
        s.ring.push(Frame(b"view", 640, 400, s.clock.now()))
        started, cancelled, release = asyncio.Event(), asyncio.Event(), asyncio.Event()

        class Provider:
            name = "ollama:test"
            supports_images = True

            async def stream(self, messages, *, images, max_tokens):
                started.set()
                try:
                    await release.wait()
                except asyncio.CancelledError:
                    cancelled.set()
                    await release.wait()  # a callback already on its way to the event loop
                yield 'done "Late."\n'

        monkeypatch.setattr(session, "get_provider", lambda *args: Provider())
        try:
            await event(s, "input.text.preview", text="Explain the title", app_pid=7)
            old_plan = s._speech_plan[-1]
            await asyncio.wait_for(started.wait(), 1)
            await event(s, "computer.input.nack", scope="escape")
            await asyncio.wait_for(cancelled.wait(), 1)
            release.set()
            await asyncio.wait_for(old_plan, 1)
            assert s._take_speech_plan("Explain the title", 7, "") is None
            assert s.current is None and not s.acted
        finally:
            release.set()
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("interruption", ["none", "stop", "new request"])
def test_late_bystander_verdict_cannot_replace_a_newer_generation(monkeypatch, interruption):
    from types import SimpleNamespace

    async def run():
        s = session.Session(Config(provider="ollama:test", decider="local"))
        started, cancelled, release = asyncio.Event(), asyncio.Event(), asyncio.Event()
        accepted = []
        s._active_utterance_step = asyncio.create_task(asyncio.Event().wait())

        async def decide(*args, **kwargs):
            started.set()
            try:
                await release.wait()
            except asyncio.CancelledError:
                cancelled.set()
                await release.wait()  # the already-issued resolver call returns late
            return SimpleNamespace(addressed=True, reason="test addressed")

        def enqueue(data, *, explicit):
            s.generation += 1
            accepted.append(data["text"])

        monkeypatch.setattr(session, "route_utterance", decide)
        monkeypatch.setattr(s, "_enqueue_utterance", enqueue)
        try:
            await event(s, "input.text.final", text="Open Notes", app_pid=7)
            verdict = next(iter(s._judging))
            await asyncio.wait_for(started.wait(), 1)
            if interruption == "stop":
                await event(s, "computer.input.nack", scope="escape")
            elif interruption == "new request":
                await event(s, "input.text.final", text="Open Calendar", app_pid=7, deliberate=True)
            if interruption != "none":
                await asyncio.wait_for(cancelled.wait(), 1)
            release.set()
            await asyncio.wait_for(verdict, 1)
            assert accepted == {
                "none": ["Open Notes"],
                "stop": [],
                "new request": ["Open Calendar"],
            }[interruption]
        finally:
            release.set()
            await s.close()

    asyncio.run(run())
