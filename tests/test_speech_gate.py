import asyncio
import json
from io import BytesIO

from PIL import Image, ImageDraw

from skydrift.config import Config
from skydrift.live.dark_region import dark_rectangle
from skydrift.server import session
from skydrift.types import Frame


def dark_frame():
    image = Image.new("RGB", (640, 400), "white")
    ImageDraw.Draw(image).rectangle((120, 90, 420, 285), fill="black")
    out = BytesIO()
    image.save(out, format="JPEG")
    return Frame(out.getvalue(), 640, 400, 0)


def test_model_gates_drawing_before_final_and_final_does_not_repeat_it(monkeypatch):
    async def run():
        s = session.Session(Config(decider="local", timing_gate_url="http://127.0.0.1:8001"))
        s.ring.push(dark_frame())
        commands, finals, decisions = [], [], []
        ack = asyncio.Event()

        class Reply:
            def raise_for_status(self):
                pass

            def json(self):
                return {"ready": len(decisions) > 1}

        class Client:
            async def post(self, url, *, json, timeout):
                decisions.append((url, json))
                return Reply()

        async def direct(items, generation, *, request):
            commands.extend(c.verb for c in items)
            await ack.wait()
            return ["circle (ok)"]

        async def event(kind, **data):
            await s.receive(json.dumps({"type": kind, "data": data}))

        monkeypatch.setattr(session, "client", lambda url: Client())
        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "_hear", finals.append)
        try:
            await event("input.barge_in", deliberate=True)
            for preview in ("open Notes", "scroll down"):
                await event("input.text.preview", text=preview, app_pid=7, gate_only=True, stable_prefix=preview)
            assert decisions == []
            text = "circle the black box"
            await event("input.text.preview", text=text, app_pid=7, gate_only=True, stable_prefix=text)
            await asyncio.wait_for(s._timing_probe, 2)
            assert commands == []
            await event("input.text.preview", text=text, app_pid=7, gate_only=True, stable_prefix=text)
            for _ in range(100):
                if commands:
                    break
                await asyncio.sleep(0.01)
            assert commands == ["circle"] and not finals
            assert decisions[-1][1]["candidates"] == ["Black rectangle"]
            await event("input.text.final", text=text, app_pid=7, deliberate=True)
            ack.set()
            await asyncio.gather(*s._judging)
            assert commands == ["circle"] and finals == []
        finally:
            await s.close()

    asyncio.run(run())


def test_dark_rectangle_has_bounded_coordinates():
    rect = dark_rectangle(dark_frame())
    assert rect is not None
    x, y, w, h = rect
    assert abs(x-120)<10 and abs(y-90)<10 and abs(w-300)<15 and abs(h-195)<15


def test_recent_views_keep_motion_without_duplicate_heartbeats():
    from skydrift.capture.ring import FrameRing

    ring = FrameRing()
    for jpeg, t, display in (
        (b"other display", 1.0, 2),
        (b"first", 1.2, 1), (b"first", 1.3, 1),
        (b"second", 1.4, 1), (b"third", 1.5, 1), (b"third", 1.6, 1),
    ):
        ring.push(Frame(jpeg, 640, 400, t, meta={"display": display}))
    assert [f.jpeg for f in ring.recent_views(3)] == [b"first", b"second", b"third"]
    assert ring.recent_views(3)[-1].t == 1.6
    assert [f.jpeg for f in ring.recent_views(3, max_age=0.25)] == [b"second", b"third"]
