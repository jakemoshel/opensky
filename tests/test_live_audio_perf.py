"""Tests for fast PCM16 resampling, cached OpenAI Realtime SSL context, and Frame.b64() caching."""
from __future__ import annotations

import array
import asyncio
import base64
from dataclasses import asdict, replace
import math
from unittest.mock import AsyncMock, patch

import pytest

from skydrift.live import base as live_base
from skydrift.live.base import resample_pcm16
from skydrift.live.openai import OpenAIRealtimeBackend, _ssl_context
from skydrift.providers.base import ProviderError
from skydrift.types import Frame


def _sine_pcm16(rate: int, duration_s: float, freq: float = 440.0) -> bytes:
    n = int(rate * duration_s)
    samples = array.array(
        "h",
        (int(16000 * math.sin(2.0 * math.pi * freq * i / rate)) for i in range(n)),
    )
    return samples.tobytes()


def test_resample_empty_and_odd_and_passthrough():
    assert resample_pcm16(b"", 16000, 24000) == b""
    assert resample_pcm16(b"\x01", 16000, 24000) == b""
    pcm = _sine_pcm16(24000, 0.05)
    assert resample_pcm16(pcm, 24000, 24000) is pcm


@pytest.mark.parametrize(
    ("src", "dst", "duration_s"),
    [
        (48000, 24000, 0.2),
        (48000, 16000, 0.2),
        (16000, 24000, 0.2),
        (24000, 16000, 0.2),
        (44100, 24000, 0.1),
        (8000, 24000, 0.1),
    ],
)
def test_resample_expected_length_and_signal_fidelity(src: int, dst: int, duration_s: float):
    pcm = _sine_pcm16(src, duration_s)
    out = resample_pcm16(pcm, src, dst)
    expected_samples = max(1, int((len(pcm) // 2) * dst / src))
    assert len(out) == expected_samples * 2
    samples = array.array("h")
    samples.frombytes(out)
    assert max(abs(s) for s in samples) > 10000


def test_resample_tiny_and_odd_byte_buffers():
    one_sample = array.array("h", [1234]).tobytes()
    out = resample_pcm16(one_sample, 16000, 24000)
    assert len(out) == 2
    out_odd = resample_pcm16(one_sample + b"\xff", 48000, 24000)
    assert len(out_odd) == 2


def test_resample_fallback_without_audioop_or_numpy(monkeypatch):
    monkeypatch.setattr(live_base, "_audioop", None)
    monkeypatch.setattr(live_base, "_np", None)
    pcm = _sine_pcm16(16000, 0.1)
    out = resample_pcm16(pcm, 16000, 24000)
    assert len(out) == int(1600 * 24000 / 16000) * 2
    pcm_44 = _sine_pcm16(44100, 0.05)
    out_44 = resample_pcm16(pcm_44, 44100, 24000)
    assert len(out_44) == max(1, int((len(pcm_44) // 2) * 24000 / 44100)) * 2


def test_resample_holds_final_source_sample():
    pcm = array.array("h", [0, 3000]).tobytes()
    expected = array.array("h", [0, 2000, 3000]).tobytes()
    assert resample_pcm16(pcm, 16000, 24000) == expected


def test_resample_10s_buffer():
    pcm = _sine_pcm16(48000, 10.0)
    out = resample_pcm16(pcm, 48000, 24000)
    assert len(out) == len(pcm) // 2


def test_openai_realtime_reuses_ssl_context():
    async def _run():
        _ssl_context.cache_clear()
        ws = AsyncMock()
        cm = AsyncMock()
        cm.__aenter__.return_value = ws
        seen_ssl = []

        def fake_connect(url, **kw):
            seen_ssl.append((url, kw.get("ssl")))
            return cm

        with patch("skydrift.live.openai.connect", side_effect=fake_connect):
            b1 = OpenAIRealtimeBackend(api_key="k", base_url="https://api.openai.com/v1")
            b2 = OpenAIRealtimeBackend(api_key="k", base_url="https://api.openai.com/v1")
            await b1.connect("sys", [])
            await b2.connect("sys", [])

        assert seen_ssl[0][1] is not None
        assert seen_ssl[0][1] is seen_ssl[1][1]

    asyncio.run(_run())


@pytest.mark.parametrize("base_url", ["ws://realtime.example/v1", "ws://127.0.0.1:9999/v1"])
def test_openai_realtime_rejects_plaintext_before_connecting(base_url):
    backend = OpenAIRealtimeBackend(api_key="k", base_url=base_url)
    with patch("skydrift.live.openai.connect") as dial:
        with pytest.raises(ProviderError, match="require wss://"):
            asyncio.run(backend.connect("sys", []))
        dial.assert_not_called()


def test_frame_b64_cache_and_invalidation():
    raw1 = b"\xff\xd8hello\xff\xd9"
    f = Frame(jpeg=raw1, width=100, height=100, t=1.0)
    first = f.b64()
    assert first == base64.b64encode(raw1).decode("ascii")
    assert f.b64() is first
    assert f.data_url() == f"data:image/jpeg;base64,{first}"
    # Mutating jpeg invalidates the cache.
    raw2 = b"\xff\xd8world\xff\xd9"
    f.jpeg = raw2
    second = f.b64()
    assert second == base64.b64encode(raw2).decode("ascii")
    assert second != first
    # Dataclass semantics stay intact (no extra field in asdict/replace).
    assert "_b64_cache" not in asdict(f)
    f_copy = replace(f, seq=2)
    assert f_copy.b64() == second
