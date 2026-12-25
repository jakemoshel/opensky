"""Small shared HTTP helpers for adapters (httpx only, no vendor SDKs)."""
from __future__ import annotations

import json
from contextlib import asynccontextmanager
from ipaddress import ip_address
from typing import Any, AsyncIterator
from urllib.parse import urlsplit

import httpx

from .base import ProviderError, StreamTiming

DEFAULT_TIMEOUT = httpx.Timeout(connect=10.0, read=60.0, write=30.0, pool=10.0)
DEFAULT_LIMITS = httpx.Limits(keepalive_expiry=120.0)
USER_AGENT = "skydrift/0.1"

_clients: dict[str, httpx.AsyncClient] = {}


def is_loopback(url: str) -> bool:
    """True when `url` points at this Mac."""
    host = urlsplit(url).hostname or ""
    if host == "localhost":
        return True
    try:
        return ip_address(host).is_loopback
    except ValueError:
        return False


def client(base_url: str = "") -> httpx.AsyncClient:
    """One pooled client per base URL so TLS sessions are reused across turns."""
    c = _clients.get(base_url)
    if c is None or c.is_closed:
        # httpx also reads the macOS system proxy, but not its "bypass" list. A
        # local model must never be asked through it.
        c = httpx.AsyncClient(
            timeout=DEFAULT_TIMEOUT,
            limits=DEFAULT_LIMITS,
            headers={"user-agent": USER_AGENT},
            trust_env=not is_loopback(base_url),
        )
        _clients[base_url] = c
    return c


async def aclose_all() -> None:
    for c in list(_clients.values()):
        await c.aclose()
    _clients.clear()


def _safe_error_text(body: bytes, limit: int = 400) -> str:
    """Error message only. Drops account ids and other echoed fields."""
    text = body.decode("utf-8", "replace")
    try:
        data = json.loads(text)
        err = data.get("error", data) if isinstance(data, dict) else data
        if isinstance(err, dict):
            text = str(err.get("message") or err.get("type") or err.get("status") or err)
        elif isinstance(err, list) and err and isinstance(err[0], dict):
            text = str(err[0].get("error", {}).get("message", err[0]))
        else:
            text = str(err)
    except (ValueError, AttributeError):
        pass
    return text[:limit]


@asynccontextmanager
async def _reaching(url: str) -> AsyncIterator[None]:
    """Say which server did not answer: httpx only says "All connection attempts failed"."""
    try:
        yield
    except (httpx.ConnectError, httpx.ConnectTimeout) as exc:
        at = httpx.URL(url)
        hint = "Is it running?" if is_loopback(url) else "Check the internet connection."
        raise ProviderError(f"cannot reach {at.netloc.decode()}. {hint}") from exc


async def sse_json(
    url: str,
    *,
    headers: dict[str, str],
    payload: dict[str, Any],
    timing: StreamTiming | None = None,
    base_url: str = "",
) -> AsyncIterator[dict[str, Any]]:
    """POST `payload` and yield each SSE `data:` JSON object as it arrives."""
    c = client(base_url)
    async with _reaching(url), c.stream("POST", url, headers=headers, json=payload) as resp:
        if timing:
            timing.mark_headers()
        if resp.status_code >= 400:
            body = await resp.aread()
            error = ProviderError(f"HTTP {resp.status_code} from {httpx.URL(url).host}: {_safe_error_text(body)}")
            error.status = resp.status_code
            raise error
        async for line in resp.aiter_lines():
            if not line or line.startswith(":"):
                continue
            if line.startswith("data:"):
                data = line[5:].strip()
                if data == "[DONE]":
                    break
                try:
                    yield json.loads(data)
                except json.JSONDecodeError:
                    continue


async def post_json(
    url: str, *, headers: dict[str, str], payload: dict[str, Any], base_url: str = "", timeout: float | None = None
) -> dict[str, Any]:
    c = client(base_url)
    async with _reaching(url):
        resp = await c.post(url, headers=headers, json=payload, timeout=timeout or DEFAULT_TIMEOUT)
    if resp.status_code >= 400:
        raise ProviderError(f"HTTP {resp.status_code} from {httpx.URL(url).host}: {_safe_error_text(resp.content)}")
    return resp.json()
