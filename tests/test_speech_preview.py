import asyncio
import json
from contextlib import aclosing

from skydrift.config import Config
from skydrift.server import session
from skydrift.types import Frame


class PreviewModel:
    name = "ollama:test"
    supports_images = True

    def __init__(self):
        self.requests = []
        self.release = asyncio.Event()

    async def stream(self, messages, *, images, max_tokens):
        self.requests.append(messages[-1].content)
        yield 'type "Friday works for me."\n'
        await self.release.wait()
        yield 'done "Drafted."\n'


def test_preview_runs_a_model_before_final_but_only_matching_speech_can_reuse_it(monkeypatch):
    async def go():
        model = PreviewModel()
        monkeypatch.setattr(session, "get_provider", lambda *args: model)
        s = session.Session(Config(provider="ollama:test", decider="local"))
        frame = Frame(b"jpg", 640, 400, 0)
        s.ring.push(frame)
        preview = {"text": "Say Friday works.", "app_pid": 42}
        event = json.dumps({"type": "input.text.preview", "data": preview})
        try:
            await s.receive(event)
            await asyncio.sleep(0)
            assert not s._speech_plan[-1].done()
            assert len(model.requests) == 1 and "Say Friday works." in model.requests[0]
            assert s.current is None and not s.acted  # preview generated text only

            heartbeat = Frame(frame.jpeg, frame.width, frame.height, 1, changed=False)
            s.ring.push(heartbeat)
            brain = s.brain(planning=True)
            brain.prepared_speech = s._take_speech_plan(preview["text"], 42, "")
            async with aclosing(brain._planner_stream([], [heartbeat], heartbeat, False)) as stream:
                assert await anext(stream) == 'type "Friday works for me."\n'
                model.release.set()
                assert [c async for c in stream] == ['done "Drafted."\n']
            assert len(model.requests) == 1

            await s.receive(event)
            assert s._take_speech_plan("Say Monday works.", 42, "") is None
            await s.receive(event)
            s.ring.push(Frame(b"other", 640, 400, 1))
            assert s._take_speech_plan(preview["text"], 42, "") is None
        finally:
            await s.close()

    asyncio.run(go())


def test_deliberate_fragment_replaces_pending_speech_and_is_addressed(monkeypatch):
    s = session.Session(Config(decider="local"))
    events = []
    monkeypatch.setattr(s, "_drop_utterances", lambda: events.append("dropped"))
    monkeypatch.setattr(s, "_enqueue_utterance", lambda data, *, explicit: events.append((data, explicit)))
    s._hear({"text": "Actually, Monday.", "deliberate": True})
    assert events == [
        "dropped",
        ({"text": "Actually, Monday.", "deliberate": True, "addressed": True}, False),
    ]


def test_navigation_preview_waits_for_final(monkeypatch):
    async def go():
        model = PreviewModel()
        monkeypatch.setattr(session, "get_provider", lambda *args: model)
        s = session.Session(Config(provider="ollama:test", decider="local"))
        s.mode = "background"
        s.ring.push(Frame(b"jpg", 640, 400, 0))
        commands = []

        async def execute(*args, **kwargs):
            commands.append(args)

        monkeypatch.setattr(s, "_run_direct_commands", execute)
        try:
            await s.receive(json.dumps({
                "type": "input.text.preview",
                "data": {"text": "Open iMessage", "app_pid": 42},
            }))
            await asyncio.sleep(0)
            assert not commands
            assert s._speech_plan is not None
            s.capabilities = {"ax.query"}
            s._prepare_speech({"text": "Open Calculator", "app_pid": 42})
            assert s._speech_plan is None
        finally:
            await s.close()

    asyncio.run(go())
