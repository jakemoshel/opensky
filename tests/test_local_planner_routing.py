"""A voice request reaches the selected local planner, not a cloud fallback."""
import asyncio
import json

import httpx
import pytest

from skydrift.config import Config
from skydrift.providers import _http
from skydrift.server.session import Session
from skydrift.telemetry import read_run
from skydrift.types import Frame


@pytest.mark.parametrize("network_ok", [True, False])
def test_confirmed_voice_uses_the_selected_ollama_endpoint_without_cloud_fallback(tmp_path, monkeypatch, network_ok):
    async def run():
        endpoint = "http://127.0.0.1:11434/v1"
        requests = []
        locations = []
        cfg = Config(provider="ollama:fixture-vision", decider="local", log_sessions=True, runs_dir=str(tmp_path))
        cfg.base_urls["ollama"] = endpoint
        monkeypatch.delenv("SKYDRIFT_OLLAMA_BASE_URL", raising=False)

        def reply(request):
            requests.append(request)
            if not network_ok:
                raise httpx.ConnectError("local test transport is unavailable", request=request)
            events = (
                {"choices": [{"delta": {"content": 'done "Fixture completes locally"\n'}}]},
                {"usage": {"prompt_tokens": 19, "completion_tokens": 4}},
            )
            payload = "".join("data: " + json.dumps(ev) + "\n\n" for ev in events)
            return httpx.Response(200, content=(payload + "data: [DONE]\n\n").encode(),
                                  headers={"content-type": "text/event-stream"})

        async with httpx.AsyncClient(transport=httpx.MockTransport(reply), trust_env=False) as mock_client:
            def client(base_url):
                locations.append(base_url)
                if base_url != endpoint:
                    pytest.fail("confirmed Ollama voice request fell back outside its selected endpoint")
                return mock_client

            monkeypatch.setattr(_http, "client", client)
            s = Session(cfg)
            async def emit(*_args, **_kwargs):
                return True
            monkeypatch.setattr(s, "emit", emit)
            try:
                await s.create({"capabilities": ["stop_barrier"]})
                s.ring.push(Frame(b"synthetic JPEG for local fixture", 640, 400, s.clock.now(), meta={"display": 1}))
                await s.receive(json.dumps({
                    "type": "input.text.final",
                    "data": {"text": "Explain this paragraph in a sentence.", "deliberate": True},
                }))
                async def until_finished():
                    while not s.job:
                        await asyncio.sleep(0)
                    await s.job

                await asyncio.wait_for(until_finished(), 2)
                assert locations == [endpoint]
                request, = requests
                assert str(request.url) == endpoint + "/chat/completions"
                body = json.loads(request.content)
                assert body["model"] == "fixture-vision"
                assert body["messages"][-1]["content"][0]["image_url"]["url"].startswith("data:image/jpeg;base64,")
                calls = [x for x in read_run(s.telemetry.path) if x.get("operation") == "plan"]
                assert [x["type"] for x in calls] == ["model_call_started", "model_call"]
                assert all(x["location"] == "local" for x in calls)
                assert calls[-1]["outcome"] == ("ok" if network_ok else "error")
                if network_ok:
                    assert calls[-1]["input_tokens"] == 19 and calls[-1]["output_tokens"] == 4
            finally:
                await s.close()
    asyncio.run(run())
