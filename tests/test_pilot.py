import json

import httpx

from skydrift.config import Config
from skydrift.providers import pilot
from skydrift.providers import _http
from skydrift.server.session import HEADER

from test_review_fixes import jpeg, next_command, push_frame, reply
from test_tier0_and_safety import run, ws_client, ws_send, ws_until


URL = "http://127.0.0.1:18045"


def test_pilot_sees_current_screen_and_recovers_with_cloud_off(monkeypatch):
    requests = []
    proposals = iter(['click 250 250\nclick 900 900\n', 'click 750 750\n', 'done "Finished."\n'])

    def handle(request):
        assert str(request.url).startswith(URL)
        if request.url.path == "/health":
            return httpx.Response(200, json={"loaded_model": "fixture"})
        assert request.url.path == "/v1/chat/completions"
        payload = json.loads(request.content)
        assert payload["model"] == "fixture"
        requests.append(payload["messages"][-1]["content"])
        event = json.dumps({"choices": [{"delta": {"content": next(proposals)}}]})
        return httpx.Response(200, text=f"data: {event}\n\ndata: [DONE]\n\n")

    async def go():
        async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as http:
            monkeypatch.setattr(pilot, "client", lambda _: http)
            monkeypatch.setattr(_http, "client", lambda _: http)
            cfg = Config(provider="none", decider="local", pilot_url=URL, app_response_timeout_s=0.05)
            async with ws_client(cfg, mode="background", capabilities=["frame.meta"]) as (ws, session):
                await push_frame(ws, session)
                await ws_send(ws, "input.text.append", text="Use the colored tile to advance this puzzle")
                first = await next_command(ws)
                assert first["line"].startswith("click 32 24")
                await ws.send(HEADER.pack(1, 1.0, 2) + jpeg("black"))
                await reply(ws, first, "target_changed")
                second = await next_command(ws)
                assert second["line"].startswith("click 96 72")
                await reply(ws, second)
                done = await next_command(ws)
                assert done["line"] == 'done "Finished."'
                assert requests[0][0]["image_url"] != requests[1][0]["image_url"]
                assert "target_changed" in requests[1][1]["text"]
                assert "click 750 750" in requests[2][1]["text"]

    run(go())


def test_pilot_offline_reports_status_and_shortcuts_still_run(monkeypatch):
    def offline(request):
        raise httpx.ConnectError("fixture unavailable", request=request)

    async def go():
        async with httpx.AsyncClient(transport=httpx.MockTransport(offline)) as http:
            monkeypatch.setattr(pilot, "client", lambda _: http)
            cfg = Config(provider="none", decider="local", pilot_url=URL)
            async with ws_client(cfg, capabilities=["frame.meta"]) as (ws, session):
                await push_frame(ws, session)
                await ws_send(ws, "input.text.append", text="Use the colored tile to advance this puzzle")
                event = await ws_until(ws, "error")
                assert event["message"] == "Pilot’s local vision server is unavailable."
                await ws_until(ws, "computer.label.updated", label="Listening")
                await ws_send(ws, "input.text.append", text="open Calculator")
                cmd = await next_command(ws)
                assert cmd["line"] == 'open_app "Calculator"'

    run(go())
