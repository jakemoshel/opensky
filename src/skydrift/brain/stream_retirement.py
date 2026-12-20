"""Bounded retirement for a pure, per-run model text transport."""
from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator, Callable
from contextlib import aclosing
from dataclasses import dataclass

from ..providers.base import ProviderError


@dataclass(frozen=True)
class _End:
    error: Exception | asyncio.CancelledError | None = None


class PlannerStreamRetirement:
    """One active producer, with room to retire at most one stuck transport.

    Only model text crosses this boundary. The consumer still owns parsing,
    safety checks, dispatch, and plan cleanup. While a retired transport is
    still cleaning up, new streams use the normal synchronous drain path.
    """

    def __init__(self):
        self._active: asyncio.Task | None = None
        self._retired: tuple[asyncio.Task, object] | None = None

    def _finished(self, task: asyncio.Task) -> None:
        if self._active is task:
            self._active = None
        if self._retired is not None and self._retired[0] is task:
            self._retired = None
        if not task.cancelled():
            task.exception()  # retrieve even a failure after the consumer left

    def cancel_retired(self) -> None:
        """One more cancellation on session close; don't join an unresponsive network cleanup."""
        if self._retired is not None:
            self._retired[0].cancel()

    async def stream(self, provider: object, open_stream: Callable[[], AsyncIterator[str]]) -> AsyncIterator[str]:
        retired = self._retired
        if retired is not None and retired[0].done():
            self._finished(retired[0])
            retired = None
        if retired is not None and retired[1] is provider:
            # Provider timing/cancel handles can be mutable. Never reuse a
            # provider instance until its earlier transport has finished.
            raise ProviderError("the previous model stream is still stopping")
        if retired is not None or self._active is not None:
            async with aclosing(open_stream()) as source:
                async for text in source:
                    yield text
            return

        queue: asyncio.Queue[str | _End] = asyncio.Queue(maxsize=4)
        withdrawn = False

        async def produce() -> None:
            error: Exception | asyncio.CancelledError | None = None
            try:
                async with aclosing(open_stream()) as source:
                    async for text in source:
                        if withdrawn:
                            return
                        await queue.put(text)
            except (Exception, asyncio.CancelledError) as exc:
                error = exc
            if not withdrawn:
                await queue.put(_End(error))

        worker = asyncio.create_task(produce())
        self._active = worker
        worker.add_done_callback(self._finished)
        try:
            while True:
                item = await queue.get()
                if isinstance(item, _End):
                    if item.error is not None:
                        raise item.error
                    return
                yield item
        finally:
            # Don't await the transport from here: cancellation may close
            # the network context slowly, or the adapter may catch it.
            withdrawn = True
            if not worker.done():
                self._retired = worker, provider
                self._active = None
                worker.cancel()
