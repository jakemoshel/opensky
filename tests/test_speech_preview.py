import asyncio
import json

from skydrift.config import Config
from skydrift.server import session
from skydrift.types import Frame


class PreviewModel:
    name = "ollama:test"
    supports_images = True

    def __init__(self):
        self.requests = []

    async def stream(self, messages, *, images, max_tokens):
        self.requests.append(messages[-1].content)
        yield 'type "Friday works for me."\n'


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
            assert await s._speech_plan[-1]
            assert len(model.requests) == 1 and "Say Friday works." in model.requests[0]
            assert s.current is None and not s.acted  # preview generated text only

            brain = s.brain(planning=True)
            brain.prepared_speech = s._take_speech_plan(preview["text"], 42, "")
            output = [c async for c in brain._planner_stream([], [frame], frame, False)]
            assert output == ['type "Friday works for me."\n']
            assert len(model.requests) == 1

            await s.receive(event)
            assert s._take_speech_plan("Say Monday works.", 42, "") is None
            await s.receive(event)
            s.ring.push(Frame(b"other", 640, 400, 1))
            assert s._take_speech_plan(preview["text"], 42, "") is None
        finally:
            await s.close()

    asyncio.run(go())
