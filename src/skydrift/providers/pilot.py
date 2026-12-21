"""The local vision planner uses the existing command stream over loopback."""
from contextlib import aclosing

import httpx

from ._http import client
from .base import ProviderError
from .openai_compatible import OpenAICompatibleProvider


class PilotProvider(OpenAICompatibleProvider):
    def __init__(self, url: str):
        super().__init__("", None, f"{url}/v1", vendor="Pilot")
        self.name = "Pilot"
        self.coordinate_space = "norm1000"
        self.health_url = f"{url}/health"

    async def stream(self, messages, *, images=(), tools=(), max_tokens=800):
        if not self.model:
            try:
                response = await client(self.base_url).get(self.health_url, timeout=2)
                response.raise_for_status()
                model = response.json().get("loaded_model")
                if not isinstance(model, str) or not model.strip():
                    raise ValueError("no model loaded")
            except (httpx.HTTPError, AttributeError, ValueError) as exc:
                raise ProviderError("Pilot’s local vision server is unavailable.") from exc
            self.model = model
        async with aclosing(super().stream(
            messages, images=images, tools=tools, max_tokens=max_tokens,
        )) as stream:
            async for chunk in stream:
                yield chunk
