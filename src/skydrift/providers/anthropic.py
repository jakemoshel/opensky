"""Anthropic Messages API (streaming SSE) over httpx."""
from __future__ import annotations

from typing import AsyncIterator, Sequence

from ._http import sse_json
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec

API_VERSION = "2023-06-01"
# The 5.5 models always think first, and thinking counts against `max_tokens`.
# Medium is quick and still plans several steps well.
EFFORT = "medium"
THINKING_ROOM = 4000
FAST_MODELS = {"claude-opus-5-5"}
# No fast mode for this account, or its own limit or capacity is used up: go on at normal speed.
FAST_REFUSED = {400, 403, 429, 529}


def build_payload(model: str, messages: list[Message], images: Sequence[Frame], max_tokens: int, *, fast: bool = False) -> dict:
    system = "\n\n".join(m.content for m in messages if m.role == "system")
    convo: list[dict] = []
    for m in messages:
        if m.role == "system":
            continue
        convo.append({"role": m.role, "content": [{"type": "text", "text": m.content}]})
    if images:
        if not convo or convo[-1]["role"] != "user":
            convo.append({"role": "user", "content": []})
        blocks = [
            {"type": "image", "source": {"type": "base64", "media_type": f.mime, "data": f.b64()}} for f in images
        ]
        # Images before the text of the last user turn, as Anthropic recommends.
        convo[-1]["content"] = blocks + [part for part in convo[-1]["content"] if part["text"]]
    payload = {"model": model, "max_tokens": max_tokens, "messages": convo, "stream": True}
    if model.endswith("-5-5"):
        payload["max_tokens"] += THINKING_ROOM
        payload["output_config"] = {"effort": EFFORT}
    if fast and model in FAST_MODELS:
        payload["speed"] = "fast"
    if system:
        # The same for every turn of a task, so Claude reads it from its cache.
        payload["system"] = [{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}]
    return payload


class AnthropicProvider:
    supports_images = True
    supports_audio_in = False

    def __init__(self, model: str, api_key: str | None, base_url: str, fast: bool = False):
        self.model = model
        self.name = f"anthropic:{model}"
        self._key = api_key
        self.base_url = base_url
        self._fast = fast
        self.timing = StreamTiming()

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
    ) -> AsyncIterator[str]:
        if not self._key:
            raise ProviderError("no Anthropic API key (set ANTHROPIC_API_KEY)")
        self.timing = StreamTiming()
        headers = {"x-api-key": self._key, "anthropic-version": API_VERSION, "content-type": "application/json"}
        payload = build_payload(self.model, messages, images, max_tokens, fast=self._fast)
        answered = False
        async for ev in self._events(headers, payload):
            kind = ev.get("type")
            if kind == "content_block_delta":
                delta = ev.get("delta", {})
                text = delta.get("text") if delta.get("type") == "text_delta" else None
                if text:
                    self.timing.mark_token()
                    answered = True
                    yield text
            elif kind == "message_start":
                usage = ev.get("message", {}).get("usage", {})
                self.timing.speed = usage.get("speed")
                self.timing.cached_input_tokens = usage.get("cache_read_input_tokens")
                self.timing.input_tokens = sum(
                    usage.get(k) or 0 for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
            elif kind == "message_delta":
                self.timing.output_tokens = ev.get("usage", {}).get("output_tokens")
                reason = ev.get("delta", {}).get("stop_reason")
                if reason == "refusal":
                    raise ProviderError("Claude declined this request")
                if reason == "max_tokens" and not answered:
                    raise ProviderError("Claude thought for too long and gave no answer")
            elif kind == "error":
                raise ProviderError(f"Anthropic error: {ev.get('error', {}).get('type', 'unknown')}")
            elif kind == "message_stop":
                break
        self.timing.mark_done()


    async def _events(self, headers: dict, payload: dict) -> AsyncIterator[dict]:
        url = f"{self.base_url}/messages"
        try:
            async for ev in sse_json(url, headers=headers, payload=payload, timing=self.timing, base_url=self.base_url):
                yield ev
        except ProviderError as exc:
            if "speed" not in payload or exc.status not in FAST_REFUSED:
                raise
            normal = {k: v for k, v in payload.items() if k != "speed"}
            async for ev in sse_json(url, headers=headers, payload=normal, timing=self.timing, base_url=self.base_url):
                yield ev


def create(model: str, config) -> AnthropicProvider:
    return AnthropicProvider(
        model, config.api_key("anthropic"), config.base_url("anthropic"), getattr(config, "claude_fast", True))
