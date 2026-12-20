import asyncio
import json
from contextlib import aclosing
from types import SimpleNamespace

import pytest

from skydrift.brain.stream_retirement import PlannerStreamRetirement
from skydrift.config import Config
from skydrift.providers.base import ProviderError
from skydrift.server import session
from skydrift.types import Frame


async def receive(s, kind, **data):
    await s.receive(json.dumps({"type": kind, "data": data}))


def image(s):
    return s.ring.push(Frame(b"fixture image", 800, 600, s.clock.now(), meta={"display": 1}))


@pytest.mark.parametrize(("negotiated", "origin", "eligible_provider", "retires"), [
    (True, "voice", True, True),
    (True, "voice", False, False),
    (False, "voice", True, False),
    (True, "typed", True, False),
    (True, "mcp", True, False),
])
def test_stop_stops_voice_consumer_even_while_old_provider_refuses_cancellation(monkeypatch, negotiated, origin, eligible_provider, retires):
    async def run():
        s = session.Session(Config(provider="ollama:test", decider="local"))
        old_started, cancel_seen, old_release, old_finished = (asyncio.Event() for _ in range(4))
        fresh_started, fresh_release = asyncio.Event(), asyncio.Event()
        events = []
        providers = []

        class StickyProvider:
            name = "ollama:test"
            supports_images = True
            planner_stream_retirable = eligible_provider

            def __init__(self, index):
                self.index = index

            async def stream(self, messages, *, images, max_tokens):
                if self.index == 0:
                    old_started.set()
                    try:
                        try:
                            await asyncio.Future()
                        except asyncio.CancelledError:
                            cancel_seen.set()
                            await old_release.wait()
                            # A late model action must never reach the old
                            # dispatcher or become text for the new request.
                            yield 'say "Late obsolete provider result"\n'
                            raise asyncio.CancelledError
                    finally:
                        old_finished.set()
                else:
                    fresh_started.set()
                    await fresh_release.wait()
                    yield 'done "Fresh run complete"\n'

        def get_provider(*args):
            provider = StickyProvider(len(providers))
            providers.append(provider)
            return provider

        async def emit(kind, **data):
            events.append((kind, data))
            return True

        monkeypatch.setattr(session, "get_provider", get_provider)
        monkeypatch.setattr(s, "emit", emit)
        await s.create({"capabilities": ["stop_barrier"] if negotiated else []})
        image(s)

        async def replace_serially():
            await receive(s, "input.barge_in", deliberate=True, stop_id="stop-1")
            image(s)
            await receive(s, "input.text.final", text="Explain this different page.", deliberate=True)

        waiter = None
        try:
            if origin == "mcp":
                s.capture = SimpleNamespace(stop=lambda: None)  # input images are provided by this fixture
                await s.call("run_task", text="Explain this paragraph", retire_voice_stream=True)
            else:
                kind = "input.text.final" if origin == "voice" else "input.text.append"
                await receive(s, kind, text="Explain this paragraph", deliberate=True)
            await asyncio.wait_for(old_started.wait(), 1)
            old_task_id = s.current

            waiter = asyncio.create_task(replace_serially())
            await asyncio.wait_for(cancel_seen.wait(), 1)
            if retires:
                await asyncio.wait_for(asyncio.shield(waiter), 0.5)
                await asyncio.wait_for(fresh_started.wait(), 0.5)
                assert not old_finished.is_set()
                assert dict(events)["computer.stop.ack"]["stop_id"] == "stop-1"
                fresh_task = s.job
                assert not fresh_task.done() and s.current != old_task_id
                old_release.set()
                await asyncio.wait_for(old_finished.wait(), 1)
                assert fresh_task is s.job and not fresh_task.done() and s.current != old_task_id
            else:
                assert not waiter.done()
                assert not fresh_started.is_set() and "computer.stop.ack" not in dict(events)
                old_release.set()
                await asyncio.wait_for(waiter, 1)
                await asyncio.wait_for(fresh_started.wait(), 1)
                fresh_task = s.job
                assert ("computer.stop.ack" in dict(events)) is negotiated

            fresh_release.set()
            await asyncio.wait_for(fresh_task, 1)
            assert old_task_id in s.stopped
            assert not any(kind == "say" and "obsolete" in data.get("text", "") for kind, data in events)
            assert len(providers) == 2 and providers[0] is not providers[1]
        finally:
            old_release.set()
            fresh_release.set()
            if waiter is not None and not waiter.done():
                await asyncio.gather(waiter, return_exceptions=True)
            await s.close()

    asyncio.run(run())


def test_a_full_retirement_slot_keeps_the_next_cancellation_in_line():
    async def run():
        retirement = PlannerStreamRetirement()
        first_open = asyncio.Event()
        first_cancel = asyncio.Event()
        first_release = asyncio.Event()
        second_open = asyncio.Event()
        second_cancel = asyncio.Event()
        second_release = asyncio.Event()

        async def sticky(opened, cancelled, release):
            opened.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cancelled.set()
                await release.wait()
                raise
            yield "unused"

        async def consume(provider, opened, cancelled, release):
            async for _ in retirement.stream(provider, lambda: sticky(opened, cancelled, release)):
                pass

        first_provider = object()
        first = asyncio.create_task(consume(first_provider, first_open, first_cancel, first_release))
        second = None
        try:
            await asyncio.wait_for(first_open.wait(), 1)
            first.cancel()
            assert isinstance((await asyncio.gather(first, return_exceptions=True))[0], asyncio.CancelledError)
            await asyncio.wait_for(first_cancel.wait(), 1)
            old_worker = retirement._retired[0]
            assert not old_worker.done()
            with pytest.raises(ProviderError, match="previous model stream"):
                async for _ in retirement.stream(first_provider, lambda: sticky(first_open, first_cancel, first_release)):
                    pass

            second = asyncio.create_task(consume(object(), second_open, second_cancel, second_release))
            await asyncio.wait_for(second_open.wait(), 1)
            second.cancel()
            await asyncio.wait_for(second_cancel.wait(), 1)
            assert not second.done() and retirement._retired[0] is old_worker
            second_release.set()
            assert isinstance((await asyncio.gather(second, return_exceptions=True))[0], asyncio.CancelledError)
        finally:
            first_release.set()
            second_release.set()
            if retirement._retired is not None:
                await asyncio.gather(retirement._retired[0], return_exceptions=True)
            if second is not None:
                await asyncio.gather(second, return_exceptions=True)

    asyncio.run(run())


def test_non_cancelled_transport_preserves_chunk_order_backpressure_and_provider_errors():
    async def run():
        retirement = PlannerStreamRetirement()
        produced = []

        async def source():
            for i in range(12):
                produced.append(i)
                yield str(i)
            raise ProviderError("fixture failure")

        async with aclosing(retirement.stream(object(), source)) as stream:
            assert await anext(stream) == "0"
            await asyncio.sleep(0)
            assert len(produced) <= 6  # first value, four buffered, and at most one pending put
            seen = []
            with pytest.raises(ProviderError, match="fixture failure"):
                async for value in stream:
                    seen.append(value)
            assert seen == [str(i) for i in range(1, 12)]
        assert retirement._retired is None

    asyncio.run(run())


def test_local_http_cancels_nested_sse_iter_when_stopped_at_first_token(monkeypatch):
    from skydrift.providers import openai_compatible

    async def run():
        closed = asyncio.Event()

        async def events(*args, **kwargs):
            try:
                yield {"choices": [{"delta": {"content": "first"}}]}
                await asyncio.Future()
            finally:
                closed.set()

        monkeypatch.setattr(openai_compatible, "sse_json", events)
        adapter = openai_compatible.OpenAICompatibleProvider("test", None, "http://127.0.0.1:11434/v1")
        assert vars(type(adapter))["planner_stream_retirable"] is True
        async with aclosing(adapter.stream([], images=())) as stream:
            assert await anext(stream) == "first"
            assert not closed.is_set()
        assert closed.is_set()

    asyncio.run(run())
