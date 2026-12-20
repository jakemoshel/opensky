import asyncio
from io import BytesIO
import json
import socket

from PIL import Image
import pytest

from skydrift.config import Config
from skydrift.server.session import HEADER, PAIRED_METADATA_LIMIT, Session

from test_tier0_and_safety import ws_client, ws_send, ws_until


def binary(seq, *, color="white", size=(16, 8), kind=1):
    if kind == 2:
        return HEADER.pack(kind, 0.5, seq) + b"\0\0"
    out = BytesIO()
    Image.new("RGB", size, color).save(out, format="JPEG")
    return HEADER.pack(kind, 0.5, seq) + out.getvalue()


async def meta(s, seq, *, display=2, **fields):
    await s.receive(json.dumps({"type": "media.frame.meta", "data": {
        "seq": seq, "display": display, "width": 16, "height": 8, "scale": 1, **fields,
    }}))


async def session(monkeypatch, paired=True):
    s = Session(Config())
    sent = {}
    async def emit(kind, **fields):
        sent[kind] = fields
        return True
    monkeypatch.setattr(s, "emit", emit)
    await s.create({"displays": [{"id": 1}], "capabilities": ["paired_frame_meta"] if paired else []})
    return s, sent


@pytest.mark.parametrize("metadata_first", [False, True])
def test_only_matching_pair_wakes_right_display_waiter(monkeypatch, metadata_first):
    async def run():
        s, sent = await session(monkeypatch)
        assert sent["session.created"]["paired_frame_meta"] is True
        s.media(binary(1))
        await meta(s, 1, display=1)
        old = s.ring.newest()
        s.want(2)
        waiter = asyncio.create_task(s.ring.wait_for(lambda f: f.seq >= 2, 1))
        await asyncio.sleep(0)
        if metadata_first:
            await meta(s, 2, changed_rect=[0, 0, 6, 4])
        else:
            s.media(binary(2, color="blue"))
        await s.receive(binary(99, kind=2))  # audio stays independent
        assert s.audio == b"\0\0"
        assert s.ring.newest() is old and s.display == 1 and not waiter.done()

        if metadata_first:
            s.media(binary(2, color="blue"))
        else:
            seen_at = s._paired_image.t
            await meta(s, 2, changed_rect=[0, 0, 6, 4])
            assert s.ring.newest().t == seen_at
        result = await waiter
        assert result is s.ring.newest() and result.meta["display"] == s.display == 2
        assert s.want_display is None and result.changed
        assert "changed_rect" not in result.meta  # different display, not relative damage
        assert old.meta["display"] == 1
        await s.close()
    asyncio.run(run())


def test_latest_pair_wins_and_late_stale_metadata_cannot_modify_frames(monkeypatch):
    async def run():
        s, _ = await session(monkeypatch)
        s.media(binary(11))
        s.media(binary(12))
        await meta(s, 11, display=8)  # older image was superseded
        assert s.ring.newest() is None and s.display == 1
        await meta(s, 12, display=3)
        delivered = s.ring.newest()
        await meta(s, 12, display=4)  # a published capture is immutable
        await meta(s, 10, display=6)
        with pytest.raises(ValueError, match="sequence"):
            s.media(binary(11))
        assert s.ring.latest(3) == [delivered]
        assert delivered.meta["display"] == s.display == 3
        await s.close()
    asyncio.run(run())


def test_metadata_orphans_are_bounded_and_extra_fields_ignored(monkeypatch):
    async def run():
        s, _ = await session(monkeypatch)
        for seq in range(100, 120):
            await meta(s, seq, window_title="must not keep")
        assert len(s._paired_metadata) == PAIRED_METADATA_LIMIT and s.display == 1
        await meta(s, 119, display=7)  # duplicate cannot alter first authoritative record
        s.media(binary(119))
        assert s.ring.newest().meta["display"] == 2
        assert "window_title" not in s.ring.newest().meta
        await s.close()
    asyncio.run(run())


@pytest.mark.parametrize("bad", [
    {"display": True}, {"display": None}, {"width": 0}, {"height": True},
    {"width": 10**20}, {"scale": float("inf")}, {"region": [1, 2, 3, 0]},
    {"changed_rect": [0, 0, 17, 8]}, {"windows": "3"},
])
def test_invalid_metadata_not_published_or_retained(monkeypatch, bad):
    async def run():
        s, _ = await session(monkeypatch)
        values = {"display": 2, **bad}
        with pytest.raises(ValueError):
            await meta(s, 1, **values)
        s.media(binary(1))
        assert s.ring.newest() is None and not s._paired_metadata
        await s.close()
    asyncio.run(run())


def test_metadata_dimensions_must_match_actual_jpeg_even_if_retried(monkeypatch):
    async def run():
        s, _ = await session(monkeypatch)
        await meta(s, 1, width=14)
        with pytest.raises(ValueError, match="JPEG dimensions"):
            s.media(binary(1))
        await meta(s, 1)
        assert s.ring.newest() is None and s._paired_image is None
        with pytest.raises(ValueError, match="sequence"):
            s.media(binary(1))
        await s.close()
    asyncio.run(run())


def test_same_geometry_heartbeat_and_coalesced_unknown_are_distinct(monkeypatch):
    async def run():
        s, _ = await session(monkeypatch)
        for seq, fields in [(1, {}), (2, {"changed_rect": []}), (3, {})]:
            s.media(binary(seq))
            await meta(s, seq, **fields)
        first, heartbeat, unknown = s.ring.latest(3)
        assert first.changed and not heartbeat.changed
        assert heartbeat.meta["changed_rect"] == []
        assert "changed_rect" not in unknown.meta
        await s.close()
    asyncio.run(run())


def test_guard_rejects_pair_before_ring_or_display_changes(monkeypatch):
    async def run():
        s, _ = await session(monkeypatch)
        class Guard:
            tripped = False
            unknown = False
            def __call__(self, jpeg):
                self.tripped = True
                return False
        stopped = asyncio.Event()
        async def stop():
            stopped.set()
        monkeypatch.setattr(s, "stop_for_guard", stop)
        s.frame_guard = Guard()
        s.media(binary(1))
        await asyncio.wait_for(stopped.wait(), 0.2)
        assert s.frame_guard.tripped and s._paired_image is None
        await meta(s, 1)
        assert s.ring.newest() is None and s.display == 1 and s._paired_image is None
        assert not s._paired_metadata
        await s.close()
    asyncio.run(run())


def test_legacy_still_pushes_jpeg_and_updates_existing_frame(monkeypatch):
    async def run():
        s, sent = await session(monkeypatch, paired=False)
        assert "paired_frame_meta" not in sent["session.created"]
        s.media(binary(1))
        first = s.ring.newest()
        assert first.meta["display"] == 1
        await s.receive(json.dumps({"type": "media.frame.meta", "data": {"seq": 1, "display": 3}}))
        assert s.ring.newest() is first and first.meta["display"] == s.display == 3
        await s.close()
    asyncio.run(run())



def test_new_privacy_guard_checks_an_already_buffered_jpeg(monkeypatch):
    async def run():
        s, _ = await session(monkeypatch)
        s.media(binary(1))
        seen = []

        class Guard:
            tripped = False
            unknown = False
            def __call__(self, jpeg):
                seen.append(jpeg)
                return False

        s.frame_guard = Guard()
        await meta(s, 1)
        assert len(seen) == 1 and s.ring.newest() is None
        await s.close()
    asyncio.run(run())


def test_paired_jpeg_cannot_block_stop_ack_or_inherit_previous_display_over_wire():
    # Cloud Linux unit sandbox can prohibit creating AF_UNIX sockets. The
    # in-memory pairing tests still run there; macOS exercises the actual wire.
    try:
        descriptor = socket.socket(socket.AF_UNIX)
    except PermissionError:
        pytest.skip("runner does not permit the fixture's local Unix socket")
    else:
        descriptor.close()

    async def run():
        async with ws_client(capabilities=["paired_frame_meta", "stop_barrier"]) as (ws, s):
            async def stop_ack(stop_id):
                await ws_send(ws, "computer.input.nack", scope="escape", stop_id=stop_id)
                return await ws_until(ws, "computer.stop.ack", stop_id=stop_id)

            await ws.send(binary(1))
            await ws_send(ws, "media.frame.meta", seq=1, display=1, width=16, height=8, scale=1)
            original = await s.ring.wait_for(lambda f: f.seq == 1, 2)
            assert original is not None and original.meta["display"] == 1
            assert s.paired_frame_meta and s.stop_barrier_enabled

            await ws.send(binary(2, color="blue"))
            ack = await stop_ack("while-image-waits")
            assert ack["generation"] == 1
            assert s.ring.newest() is original and s.display == 1

            await ws_send(ws, "media.frame.meta", seq=2, display=2, width=16, height=8, scale=1)
            received = await s.ring.wait_for(lambda f: f.seq == 2, 2)
            assert received is not None and received.meta["display"] == 2

    asyncio.run(run())
