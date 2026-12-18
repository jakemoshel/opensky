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

            brain = s.brain(planning=True)
            brain.prepared_speech = s._take_speech_plan(preview["text"], 42, "")
            async with aclosing(brain._planner_stream([], [frame], frame, False)) as stream:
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


def test_early_navigation_runs_one_step_and_preserves_final_remainder(monkeypatch):
    async def go():
        s = session.Session(Config(provider="ollama:test", decider="local"))
        s.mode = "background"
        frame = Frame(b"jpg", 640, 400, 0)
        s.ring.push(frame)
        acted = []

        async def execute(commands, generation, *, request):
            command, = commands
            acted.append(command.raw)
            assert generation == s.generation
            if command.verb == "open_app":
                s.app_opened(command.args["app"])
            return [command.raw + " (ok)"]

        monkeypatch.setattr(s, "_run_direct_commands", execute)
        try:
            assert s._preview_navigation("Open iMessage", frame)
            await s._early_navigation[-1]
            assert acted == ['open_app "Messages"']
            assert s._preview_navigation("Open iMessage and text Ethan", frame)
            assert acted == ['open_app "Messages"']
            item = {"_early_navigation": s._early_navigation, "app_name": "Finder"}
            remainder = await s._apply_early_navigation(item, "Open iMessage and text Ethan, I'm coming.")
            assert remainder == "text Ethan, I'm coming."
            assert item["app_name"] == "Messages"
            assert await s._apply_early_navigation(item, "Open Notes") == "Open Notes"
            s._cancel_early_navigation()

            assert s._preview_navigation("Scroll up", frame)
            await s._early_navigation[-1]
            assert acted[-1] == "scroll 320 200 0 -380"
            item = {"_early_navigation": s._early_navigation}
            assert await s._apply_early_navigation(item, "Scroll up.") == ""
            assert s._navigation_clause("Open Slack.com") is None
            assert s._navigation_clause("Send a message") is None
        finally:
            await s.close()

    asyncio.run(go())
