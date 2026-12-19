"""Thread-safe ring buffer of timestamped frames with async waiting."""
from __future__ import annotations

import asyncio
import threading
from collections import deque

from ..types import Frame


class FrameRing:
    def __init__(self, size: int = 8):
        self._frames: deque[Frame] = deque(maxlen=size)
        self._lock = threading.Lock()
        self._seq = 0
        self.last_changed_t: float | None = None
        self._waiters: list[tuple[asyncio.AbstractEventLoop, asyncio.Future[None]]] = []

    @staticmethod
    def _resolve_waiter(fut: asyncio.Future[None]) -> None:
        if not fut.done():
            fut.set_result(None)

    def _wake_waiters_locked(self) -> None:
        if not self._waiters:
            return
        waiters = self._waiters
        self._waiters = []
        for loop, fut in waiters:
            if not fut.done():
                try:
                    loop.call_soon_threadsafe(self._resolve_waiter, fut)
                except RuntimeError:
                    pass

    def notify(self) -> None:
        """Wake active async waiters (e.g. after an in-place frame metadata update)."""
        with self._lock:
            self._wake_waiters_locked()

    def push(self, frame: Frame, *, seq: int | None = None) -> Frame:
        with self._lock:
            self._seq = self._seq + 1 if seq is None else seq
            frame.seq = self._seq
            self._frames.append(frame)
            if frame.changed:
                self.last_changed_t = frame.t
            self._wake_waiters_locked()
        return frame

    def latest(self, n: int = 1) -> list[Frame]:
        with self._lock:
            return list(self._frames)[-n:] if n > 0 else []

    def recent_views(self, count: int, max_age: float = 1.5) -> list[Frame]:
        """Distinct same-geometry views, oldest first and the current frame last."""
        frames = self.latest(self._frames.maxlen or 1)
        if not frames or count <= 0:
            return []
        newest = frames[-1]
        views = [newest]
        for frame in reversed(frames[:-1]):
            if len(views) >= count or newest.t - frame.t > max_age:
                break
            if frame.meta.get("display") != newest.meta.get("display"):
                continue
            if (
                (frame.width, frame.height, frame.display) != (newest.width, newest.height, newest.display)
                or any(frame.meta.get(k) != newest.meta.get(k) for k in ("region", "scale"))
            ):
                break
            if frame.jpeg != views[-1].jpeg:
                views.append(frame)
        return list(reversed(views))

    def newest(self) -> Frame | None:
        with self._lock:
            return self._frames[-1] if self._frames else None

    @property
    def seq(self) -> int:
        return self._seq

    def changed_after(self, t: float) -> Frame | None:
        """First kept frame marked changed with capture time > t."""
        with self._lock:
            for f in self._frames:
                if f.changed and f.t > t:
                    return f
        return None

    async def wait_for(self, predicate, timeout: float, poll: float = 0.015) -> Frame | None:
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            with self._lock:
                for f in self._frames:
                    if predicate(f):
                        return f
                remaining = deadline - loop.time()
                if remaining <= 0:
                    return None
                fut: asyncio.Future[None] = loop.create_future()
                entry = (loop, fut)
                self._waiters.append(entry)
            try:
                await asyncio.wait_for(fut, timeout=remaining)
            except TimeoutError:
                return None
            finally:
                with self._lock:
                    try:
                        self._waiters.remove(entry)
                    except ValueError:
                        pass

    async def wait_first(self, timeout: float = 5.0) -> Frame | None:
        return await self.wait_for(lambda f: True, timeout)

    async def wait_change_after(self, t: float, timeout: float) -> Frame | None:
        return await self.wait_for(lambda f: f.changed and f.t > t, timeout)
