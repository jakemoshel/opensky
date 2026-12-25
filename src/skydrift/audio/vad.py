"""Energy VAD with adaptive noise floor and hangover. Pure Python."""
from __future__ import annotations

import math
import operator
import struct
import warnings
from collections import deque
from dataclasses import dataclass, field

try:
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", DeprecationWarning)
        import audioop as _audioop
except ImportError:
    _audioop = None  # Python 3.13+ where stdlib audioop was removed


def rms_dbfs(pcm: bytes) -> float:
    n_bytes = len(pcm) & ~1
    if n_bytes == 0:
        return -120.0
    buf = pcm if n_bytes == len(pcm) else pcm[:n_bytes]
    if _audioop is not None:
        rms = _audioop.rms(buf, 2)
        if rms <= 0:
            return -120.0
        return 20.0 * math.log10(rms / 32768.0)
    samples = struct.unpack(f"{n_bytes // 2}h", buf)
    acc = sum(map(operator.mul, samples, samples)) / len(samples)
    if acc <= 0:
        return -120.0
    return 20.0 * math.log10(math.sqrt(acc) / 32768.0)


class VADEvent:
    __slots__ = ("kind", "t", "_pcm", "_buf", "_length")

    def __init__(
        self,
        kind: str,
        pcm: bytes = b"",
        t: float = 0.0,
        *,
        _buf: bytearray | None = None,
        _length: int = 0,
    ) -> None:
        self.kind = kind  # start | speech | end
        self.t = t  # seconds since stream start
        self._pcm: bytes | None = None if _buf is not None else pcm
        self._buf = _buf
        self._length = _length

    @property
    def pcm(self) -> bytes:
        """Whole utterance so far (speech) or final (end), materialized lazily."""
        if self._pcm is None:
            assert self._buf is not None
            self._pcm = bytes(self._buf[: self._length])
            self._buf = None
        return self._pcm

    @pcm.setter
    def pcm(self, value: bytes) -> None:
        self._pcm = value
        self._buf = None
        self._length = 0

    def __eq__(self, other: object) -> bool:
        if not isinstance(other, VADEvent):
            return NotImplemented
        return (self.kind, self.t, self.pcm) == (other.kind, other.t, other.pcm)

    def __repr__(self) -> str:
        n = self._length if self._pcm is None else len(self._pcm)
        return f"VADEvent(kind={self.kind!r}, pcm=<{n}B>, t={self.t!r})"


@dataclass
class EnergyVAD:
    rate: int = 16000
    margin_db: float = 12.0  # above the noise floor
    min_db: float = -45.0  # absolute floor for speech
    start_ms: int = 90  # speech needed to open
    hangover_ms: int = 500  # silence needed to close
    max_utterance_s: float = 20.0
    noise_db: float = -60.0
    _voiced_ms: int = 0
    _silent_ms: int = 0
    _active: bool = False
    _buf: bytearray = field(default_factory=bytearray)
    _pre: deque[bytes] = field(default_factory=lambda: deque(maxlen=10))
    _t: float = 0.0

    def feed(self, pcm: bytes) -> list[VADEvent]:
        ms = int(len(pcm) / 2 / self.rate * 1000)
        self._t += ms / 1000
        db = rms_dbfs(pcm)
        voiced = db > max(self.min_db, self.noise_db + self.margin_db)
        if not voiced and not self._active:
            self.noise_db = 0.95 * self.noise_db + 0.05 * db
        out: list[VADEvent] = []
        if not self._active:
            self._pre.append(pcm)
            self._voiced_ms = self._voiced_ms + ms if voiced else 0
            if self._voiced_ms >= self.start_ms:
                self._active = True
                self._silent_ms = 0
                self._buf = bytearray(b"".join(self._pre))
                out.append(VADEvent("start", t=self._t))
            return out
        self._buf.extend(pcm)
        self._silent_ms = 0 if voiced else self._silent_ms + ms
        if self._silent_ms >= self.hangover_ms or len(self._buf) / 2 / self.rate >= self.max_utterance_s:
            final_pcm = bytes(self._buf)
            out.append(VADEvent("speech", final_pcm, self._t))
            out.append(VADEvent("end", final_pcm, self._t))
            self._active = False
            self._voiced_ms = 0
            self._buf = bytearray()
            self._pre.clear()
        else:
            out.append(VADEvent("speech", t=self._t, _buf=self._buf, _length=len(self._buf)))
        return out

    def flush(self) -> list[VADEvent]:
        if self._active and self._buf:
            self._active = False
            pcm, self._buf = bytes(self._buf), bytearray()
            return [VADEvent("end", pcm, self._t)]
        return []
