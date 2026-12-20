import asyncio
import json

import httpx
import pytest

from skydrift.config import Config, load_config, split_spec
from skydrift.decide import get_decider
from skydrift.providers import _http, get_provider
from skydrift.providers.base import Message, ProviderError
from skydrift.types import Frame

FRAME = Frame(b"jpg", 4, 2, 0.0)
MSGS = [Message("system", "sys"), Message("user", "do it")]


def sse(events):
    body = "".join(f"data: {json.dumps(e)}\n\n" for e in events) + "data: [DONE]\n\n"
    return httpx.Response(200, content=body.encode(), headers={"content-type": "text/event-stream"})


@pytest.fixture
def mock(monkeypatch):
    seen = []

    def install(handler):
        def wrapped(request):
            seen.append(request)
            return handler(request)

        c = httpx.AsyncClient(transport=httpx.MockTransport(wrapped))
        monkeypatch.setattr(_http, "client", lambda base_url="": c)
        return seen

    return install


def collect(provider, images=(FRAME,)):
    async def go():
        return [c async for c in provider.stream(MSGS, images=images, max_tokens=50)]

    return asyncio.run(go())


def cfg_with(monkeypatch, **env):
    for k, v in env.items():
        monkeypatch.setenv(k, v)
    return Config()


def test_anthropic_stream(mock, monkeypatch):
    seen = mock(lambda r: sse([
        {"type": "message_start", "message": {"usage": {"speed": "fast", "input_tokens": 2, "cache_read_input_tokens": 9, "cache_creation_input_tokens": 1}}},
        {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "click 1 "}},
        {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "2\n"}},
        {"type": "message_delta", "usage": {"output_tokens": 4}},
        {"type": "message_stop"},
    ]))
    p = get_provider("anthropic:claude-haiku-5-5", cfg_with(monkeypatch, ANTHROPIC_API_KEY="k"))
    assert "".join(collect(p)) == "click 1 2\n"
    body = json.loads(seen[0].content)
    assert seen[0].headers["x-api-key"] == "k"
    assert body["system"] == [{"type": "text", "text": "sys", "cache_control": {"type": "ephemeral"}}]
    assert body["stream"] is True
    assert body["messages"][0]["content"][0]["type"] == "image"
    assert p.timing.speed == "fast"
    assert p.timing.cached_input_tokens == 9
    assert p.timing.input_tokens == 12 and p.timing.first_token_at is not None


@pytest.mark.parametrize("model", ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"])
def test_claude_5_5_works_at_medium_effort_with_room_to_think(mock, monkeypatch, model):
    seen = mock(lambda r: sse([{"type": "message_stop"}]))
    collect(get_provider(f"anthropic:{model}", cfg_with(monkeypatch, ANTHROPIC_API_KEY="k")))
    body = json.loads(seen[0].content)
    assert body["output_config"] == {"effort": "medium"}
    assert body["max_tokens"] >= 4000  # thinking counts, and a short cap would cut the commands off
    assert "thinking" not in body  # Opus 5.5 refuses to have it switched off


def test_opus_5_5_runs_in_fast_mode_unless_it_is_turned_off(mock, monkeypatch):
    seen = mock(lambda r: sse([{"type": "message_stop"}]))
    cfg = cfg_with(monkeypatch, ANTHROPIC_API_KEY="k")
    collect(get_provider("anthropic:claude-opus-5-5", cfg))
    collect(get_provider("anthropic:claude-sonnet-5-5", cfg))  # has no fast mode, and refuses the field
    cfg.claude_fast = False
    collect(get_provider("anthropic:claude-opus-5-5", cfg))
    assert [json.loads(r.content).get("speed") for r in seen] == ["fast", None, None]


def test_opus_goes_on_at_normal_speed_when_fast_mode_is_refused(mock, monkeypatch):
    def answer(request):
        if json.loads(request.content).get("speed"):
            return httpx.Response(429, json={"error": {"message": "fast mode rate limit"}})
        return sse([{"type": "content_block_delta", "delta": {"type": "text_delta", "text": "click 1 2\n"}}, {"type": "message_stop"}])

    seen = mock(answer)
    p = get_provider("anthropic:claude-opus-5-5", cfg_with(monkeypatch, ANTHROPIC_API_KEY="k"))
    assert "".join(collect(p)) == "click 1 2\n"
    assert len(seen) == 2


def test_a_wrong_key_is_asked_once(mock, monkeypatch):
    seen = mock(lambda r: httpx.Response(401, json={"error": {"message": "invalid x-api-key"}}))
    with pytest.raises(ProviderError, match="401"):
        collect(get_provider("anthropic:claude-opus-5-5", cfg_with(monkeypatch, ANTHROPIC_API_KEY="k")))
    assert len(seen) == 1


def test_older_claude_models_get_no_effort(mock, monkeypatch):
    seen = mock(lambda r: sse([{"type": "message_stop"}]))
    collect(get_provider("anthropic:claude-haiku-4-5", cfg_with(monkeypatch, ANTHROPIC_API_KEY="k")))
    body = json.loads(seen[0].content)
    assert "output_config" not in body and body["max_tokens"] == 50


def test_a_refusal_or_a_cut_off_answer_from_claude_is_an_error(mock, monkeypatch):
    for reason, words in (("refusal", "declined"), ("max_tokens", "too long")):
        mock(lambda r, reason=reason: sse([
            {"type": "message_delta", "delta": {"stop_reason": reason}, "usage": {"output_tokens": 4}},
            {"type": "message_stop"},
        ]))
        p = get_provider("anthropic:claude-opus-5-5", cfg_with(monkeypatch, ANTHROPIC_API_KEY="k"))
        with pytest.raises(ProviderError, match=words):
            collect(p)


def test_gemini_stream(mock, monkeypatch):
    seen = mock(lambda r: sse([
        {"candidates": [{"content": {"parts": [{"text": "thinking", "thought": True}, {"text": "press return\n"}]}}]},
        {"usageMetadata": {"promptTokenCount": 9, "candidatesTokenCount": 3}},
    ]))
    p = get_provider("gemini:gemini-3.1-flash-lite", cfg_with(monkeypatch, GEMINI_API_KEY="g"))
    assert collect(p) == ["press return\n"]
    req = seen[0]
    assert req.url.path.endswith(":streamGenerateContent") and req.headers["x-goog-api-key"] == "g"
    body = json.loads(req.content)
    assert body["systemInstruction"]["parts"][0]["text"] == "sys"
    assert "inline_data" in body["contents"][0]["parts"][0]
    assert body["generationConfig"]["thinkingConfig"] == {"thinkingLevel": "minimal"}


def test_vercel_ai_gateway_streams_vision_with_the_gateway_key(mock, monkeypatch):
    seen = mock(lambda r: sse([{"choices": [{"delta": {"content": "done \"Finished\"\n"}}]}]))
    cfg = cfg_with(monkeypatch, AI_GATEWAY_API_KEY="test-gateway-key", VERCEL_TOKEN="test-account-token")
    provider = get_provider("vercel-ai-gateway", cfg)

    assert collect(provider) == ['done "Finished"\n']
    request, = seen
    assert str(request.url) == "https://ai-gateway.vercel.sh/v1/chat/completions"
    assert request.headers["authorization"] == "Bearer test-gateway-key"
    payload = json.loads(request.content)
    assert payload["model"] == "moonshotai/kimi-k3.1-pro"
    assert payload["stream"] is True
    assert payload["messages"][-1]["content"][0]["type"] == "image_url"


def test_openrouter_and_compatible(mock, monkeypatch):
    seen = mock(lambda r: sse([
        {"choices": [{"delta": {"content": "wait 5"}}]},
        {"choices": [{"delta": {"content": "\n"}}], "usage": {"prompt_tokens": 7, "completion_tokens": 2}},
    ]))
    cfg = cfg_with(monkeypatch, OPENROUTER_API_KEY="o")
    p = get_provider("openrouter:any/model-id:free", cfg)
    assert p.model == "any/model-id:free"
    assert "".join(collect(p)) == "wait 5\n"
    body = json.loads(seen[0].content)
    assert seen[0].url.host == "openrouter.ai" and seen[0].headers["authorization"] == "Bearer o"
    assert body["messages"][-1]["content"][0]["image_url"]["url"].startswith("data:image/jpeg;base64,")
    assert body["reasoning"] == {"enabled": False}
    local = get_provider("ollama:llava", cfg)
    collect(local, images=())
    assert seen[1].url.host == "localhost" and seen[1].url.port == 11434
    assert "authorization" not in seen[1].headers


def test_http_error_is_sanitized(mock, monkeypatch):
    mock(lambda r: httpx.Response(404, json={"error": {"message": "model gone", "code": 404}, "user_id": "user_secret"}))
    p = get_provider("openrouter:x/y", cfg_with(monkeypatch, OPENROUTER_API_KEY="o"))
    with pytest.raises(ProviderError) as e:
        collect(p)
    assert "model gone" in str(e.value) and "user_secret" not in str(e.value)


def test_missing_key_errors_without_network(monkeypatch):
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    monkeypatch.delenv("CLAUDE_API_KEY", raising=False)
    p = get_provider("anthropic:x", Config())
    with pytest.raises(ProviderError):
        collect(p)


def test_registry_and_config(monkeypatch, tmp_path):
    assert split_spec("openrouter:a/b:free") == ("openrouter", "a/b:free")
    with pytest.raises(ValueError):
        get_provider("nope:x")
    with pytest.raises(ValueError):
        get_provider("anthropic")
    assert get_decider("local").name == "local"
    assert get_decider("fake").name == "fake"
    monkeypatch.setenv("MY_CLAUDE", "secret-value-123")
    toml = tmp_path / "c.toml"
    toml.write_text('provider = "anthropic:m"\nmax_turns = 9\n[keys]\nanthropic = "MY_CLAUDE"\n')
    cfg = load_config(toml)
    assert cfg.provider == "anthropic:m" and cfg.max_turns == 9
    assert cfg.api_key("anthropic") == "secret-value-123" and cfg.api_key_source("anthropic") == "MY_CLAUDE"
    assert "secret-value-123" not in json.dumps(cfg.public_dict())
    monkeypatch.setenv("SKYDRIFT_MAX_TURNS", "4")
    assert load_config(toml).max_turns == 4


def test_gemini_thinking_defaults_and_400_retry(mock, monkeypatch):
    from skydrift.providers.gemini import default_thinking

    assert default_thinking("gemini-2.5-flash") == {"thinkingBudget": 0}
    assert default_thinking("gemini-3.5-flash-lite") == {"thinkingLevel": "minimal"}
    assert default_thinking("gemini-3-pro") is None

    def handler(request):
        body = json.loads(request.content)
        if "thinkingConfig" in body["generationConfig"]:
            return httpx.Response(400, json={"error": {"message": "Request contains an invalid argument."}})
        return sse([{"candidates": [{"content": {"parts": [{"text": "wait 1\n"}]}}]}])

    seen = mock(handler)
    p = get_provider("gemini:gemini-3.5-flash-lite", cfg_with(monkeypatch, GEMINI_API_KEY="g"))
    assert collect(p) == ["wait 1\n"]
    assert len(seen) == 2 and p.thinking is None
