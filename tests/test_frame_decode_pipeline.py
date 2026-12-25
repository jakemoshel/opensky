"""Unit and regression tests for the frame-decode pipeline optimizations."""
from __future__ import annotations

import asyncio
from io import BytesIO

import pytest
from PIL import Image, ImageDraw

from skydrift.capture.gate import ChangeGate, THUMB, thumbnail
from skydrift.commands import parse_line
from skydrift.config import Config
from skydrift.live.agent import LiveAgent, _diff_thumbs, _frame_thumb, diff_box
from skydrift.live.base import LiveBackend, LiveEvent
from skydrift.live.dark_region import dark_rectangle
from skydrift.privacy import FrameGuard, lit_outside_rects
from skydrift.server.dispatch import stale, stale_async
from skydrift.server.session import HEADER, Session
from skydrift.types import Frame


def _make_jpeg(size=(400, 300), fill="black", draw_fn=None, quality=85) -> bytes:
    im = Image.new("RGB", size, fill)
    if draw_fn is not None:
        draw_fn(ImageDraw.Draw(im))
    buf = BytesIO()
    im.save(buf, "JPEG", quality=quality)
    return buf.getvalue()


# ---------------------------------------------------------------------------
# 1. Session.media() JPEG validation & truncation rejection
# ---------------------------------------------------------------------------

@pytest.mark.parametrize("size", [(4, 4), (400, 300), (1280, 800), (2560, 1600)])
def test_session_media_preserves_full_dimensions_with_draft_validation(size):
    s = Session(Config(provider="fake:scripted", decider="local"))
    jpg = _make_jpeg(size=size, fill=(30, 60, 90))
    s.media(HEADER.pack(1, 0.1, 1) + jpg)
    f = s.ring.newest()
    assert f is not None
    assert (f.width, f.height) == size
    assert f.changed is True


@pytest.mark.parametrize("mode", ["empty", "garbage", "header_only", "half", "missing_eoi_10", "missing_eoi_2"])
def test_session_media_rejects_truncated_and_corrupt_jpegs(mode):
    valid = _make_jpeg(size=(1280, 800), fill=(40, 80, 120), draw_fn=lambda d: d.rectangle((100, 100, 600, 500), fill="white"))
    bad_payloads = {
        "empty": b"",
        "garbage": b"not-a-jpeg-payload",
        "header_only": valid[:40],
        "half": valid[: len(valid) // 2],
        "missing_eoi_10": valid[:-10],
        "missing_eoi_2": valid[:-2],
    }
    s = Session(Config(provider="fake:scripted", decider="local"))
    with pytest.raises(Exception):
        s.media(HEADER.pack(1, 0.1, 1) + bad_payloads[mode])
    assert s.ring.newest() is None


def test_session_media_rejects_oversized_jpeg():
    s = Session(Config(provider="fake:scripted", decider="local"))
    # 4001 * 4001 = 16,008,001 > 16,000,000
    jpg = _make_jpeg(size=(4001, 4001), fill="black", quality=50)
    with pytest.raises(ValueError, match="frame too large"):
        s.media(HEADER.pack(1, 0.1, 1) + jpg)
    assert s.ring.newest() is None


# ---------------------------------------------------------------------------
# 2. FrameGuard mask caching, invalidation, large-frame draft & boundary check
# ---------------------------------------------------------------------------

def test_frame_guard_caches_mask_and_invalidates_on_learn():
    size = (1280, 800)
    rect_a = [[300, 150, 600, 450]]
    rect_b = [[100, 100, 300, 300]]
    jpg_a = _make_jpeg(size=size, fill="black", draw_fn=lambda d: d.rectangle((310, 160, 890, 590), fill="white"))

    g = FrameGuard(rect_a, size=size)
    assert g(jpg_a) is True
    assert len(g._mask_cache) == 1
    cached_entry = next(iter(g._mask_cache.values()))

    # Second call reuses exact same mask object
    assert g(jpg_a) is True
    assert len(g._mask_cache) == 1
    assert next(iter(g._mask_cache.values())) is cached_entry

    # Learning new rects for same size invalidates old cached mask
    g.learn(size, rect_b)
    assert len(g._mask_cache) == 0
    # Now jpg_a has white content outside rect_b -> trips guard
    assert g(jpg_a) is False
    assert g.tripped is not None


def test_frame_guard_large_frame_boundary_accuracy():
    size = (1280, 800)
    win = [[320, 160, 640, 480]]

    # Small leak (~0.3% of outside area) -> should pass limit=0.005
    def draw_small_leak(d):
        d.rectangle((320, 160, 960, 640), fill="white")
        d.rectangle((10, 10, 50, 60), fill="white")  # ~2000 px / ~716k outside ~= 0.0028

    # Larger leak (~0.8% of outside area) -> should fail limit=0.005
    def draw_over_leak(d):
        d.rectangle((320, 160, 960, 640), fill="white")
        d.rectangle((10, 10, 110, 75), fill="white")  # ~6500 px / ~716k outside ~= 0.009

    jpg_small = _make_jpeg(size=size, fill="black", draw_fn=draw_small_leak)
    jpg_over = _make_jpeg(size=size, fill="black", draw_fn=draw_over_leak)

    assert lit_outside_rects(jpg_small, win) <= 0.005
    assert lit_outside_rects(jpg_over, win) > 0.005

    g_pass = FrameGuard(win, size=size, limit=0.005)
    assert g_pass(jpg_small) is True

    g_fail = FrameGuard(win, size=size, limit=0.005)
    assert g_fail(jpg_over) is False
    assert g_fail.tripped is not None

    # Thin low-contrast lines outside window (1px gray=70 every 4 rows -> would average < 24 at 1/4 scale)
    def draw_thin_gray_lines(d):
        d.rectangle((320, 160, 960, 640), fill="white")
        for y in range(10, 750, 4):
            d.line((10, y, 280, y), fill=(70, 70, 70))

    jpg_thin = _make_jpeg(size=size, fill="black", draw_fn=draw_thin_gray_lines, quality=95)
    assert lit_outside_rects(jpg_thin, win) > 0.005
    g_thin = FrameGuard(win, size=size, limit=0.005)
    assert g_thin(jpg_thin) is False
    assert g_thin.tripped is not None


# ---------------------------------------------------------------------------
# 3. LiveAgent._frames() thumbnail diffing, cropping, and clean disconnect
# ---------------------------------------------------------------------------

class _FakeBackend(LiveBackend):
    name = "fake-test"
    max_fps = 30.0
    prefers_crops = True

    def __init__(self):
        self.sent: list[tuple[Frame, str]] = []
        self._q: asyncio.Queue[LiveEvent] = asyncio.Queue()
        self.closed = False

    async def connect(self, system_prompt: str, tools) -> None:
        pass

    async def send_frame(self, frame: Frame, note: str = "") -> bool:
        self.sent.append((frame, note))
        return True

    async def send_audio(self, pcm: bytes, rate: int = 24000) -> None:
        pass

    async def send_tool_result(self, call_id: str, name: str, result: dict) -> None:
        pass

    async def events(self):
        while not self.closed:
            ev = await self._q.get()
            yield ev
            if ev.kind == "closed":
                return

    async def close(self) -> None:
        self.closed = True
        await self._q.put(LiveEvent("closed"))


def test_diff_box_and_thumb_diff_detect_localized_change():
    im1 = Image.new("RGB", (640, 400), (20, 20, 20))
    im2 = im1.copy()
    ImageDraw.Draw(im2).rectangle((100, 80, 160, 140), fill=(240, 240, 240))

    assert diff_box(None, im1) == (1.0, (0, 0, 640, 400))
    assert diff_box(im1, im1) == (0.0, None)
    frac, box = diff_box(im1, im2)
    assert box is not None and 0.0 < frac < 0.1
    assert box[0] <= 105 and box[1] <= 85 and box[2] >= 155 and box[3] >= 135

    b1, b2 = BytesIO(), BytesIO()
    im1.save(b1, "JPEG", quality=85)
    im2.save(b2, "JPEG", quality=85)
    sz1, th1 = _frame_thumb(b1.getvalue())
    sz2, th2 = _frame_thumb(b2.getvalue())
    assert sz1 == sz2 == (640, 400)
    assert _diff_thumbs(th1, th1, sz1) == (0.0, None)
    tfrac, tbox = _diff_thumbs(th1, th2, sz2)
    assert tbox is not None and 0.0 < tfrac < 0.1

    # Small 10x12 update on a 4K frame is still detected (not blurred below threshold)
    j4k_a = _make_jpeg(size=(3840, 2160), fill=(245, 245, 245))
    j4k_b = _make_jpeg(size=(3840, 2160), fill=(245, 245, 245), draw_fn=lambda d: d.rectangle((400, 300, 410, 312), fill=(20, 20, 20)))
    fsz, ta = _frame_thumb(j4k_a)
    _, tb = _frame_thumb(j4k_b)
    _, small_box = _diff_thumbs(ta, tb, fsz)
    assert small_box is not None


def test_live_agent_frames_skips_identical_crops_small_and_closes_cleanly():
    async def go():
        s = Session(Config(provider="fake:scripted", decider="local", grounder=""))
        backend = _FakeBackend()
        agent = LiveAgent(s, backend, resolver=None, decider=None, idle_gap_s=0.0)
        await agent.start()
        agent.last_voice_t = s.clock.now() + 1000.0

        jpg1 = _make_jpeg(size=(1280, 800), fill=(25, 25, 25))
        jpg2 = _make_jpeg(size=(1280, 800), fill=(25, 25, 25), draw_fn=lambda d: d.rectangle((200, 200, 260, 260), fill="white"))

        # 1. Initial frame -> sent full
        s.media(HEADER.pack(1, 0.1, 1) + jpg1)
        await asyncio.sleep(0.08)
        assert agent.metrics.frames_sent == 1
        assert agent.metrics.crops_sent == 0

        # 2. Identical frame -> skipped
        s.media(HEADER.pack(1, 0.2, 2) + jpg1)
        await asyncio.sleep(0.08)
        assert agent.metrics.frames_sent == 1
        assert agent.metrics.frames_skipped >= 1

        # 3. Small localized change -> cropped and sent
        s.media(HEADER.pack(1, 0.3, 3) + jpg2)
        await asyncio.sleep(0.08)
        assert agent.metrics.frames_sent == 2
        assert agent.metrics.crops_sent == 1
        sent_frame, note = backend.sent[-1]
        assert "Screen update:" in note
        assert sent_frame.width < 1280 and sent_frame.height < 800

        # 4. Dropped connection mid-stream closes cleanly without errors
        s.media(HEADER.pack(1, 0.4, 4) + jpg1)
        await agent.close()
        assert agent.closed is True
        assert agent.metrics.errors == []

    asyncio.run(go())


# ---------------------------------------------------------------------------
# 4. dispatch.stale() & stale_async()
# ---------------------------------------------------------------------------

def test_stale_async_matches_stale_sync():
    jpg1 = _make_jpeg(size=(1280, 800), fill=(30, 30, 30))
    jpg2 = _make_jpeg(size=(1280, 800), fill=(30, 30, 30), draw_fn=lambda d: d.rectangle((500, 400, 560, 460), fill="red"))
    f1 = Frame(jpg1, 1280, 800, 1.0, seq=1, meta={"display": 1})
    f2 = Frame(jpg2, 1280, 800, 3.0, seq=2, meta={"display": 1})

    cmd_same = parse_line("click 100 100")
    cmd_changed = parse_line("click 520 420")

    async def go():
        assert await stale_async(cmd_same, f1, f2, 3.5) is False
        assert stale(cmd_same, f1, f2, 3.5) is False
        assert await stale_async(cmd_changed, f1, f2, 3.5) is True
        assert stale(cmd_changed, f1, f2, 3.5) is True
        # Within 1.5s grace window -> fast-path False
        assert await stale_async(cmd_changed, f1, f2, 2.0) is False

    asyncio.run(go())


# ---------------------------------------------------------------------------
# 5. capture.gate.thumbnail() & ChangeGate
# ---------------------------------------------------------------------------

def test_capture_gate_thumbnail_and_change_gate():
    im1 = Image.new("RGB", (1280, 800), (40, 40, 40))
    im2 = im1.copy()
    ImageDraw.Draw(im2).rectangle((100, 100, 900, 600), fill=(220, 220, 220))

    th1 = thumbnail(im1)
    assert th1.mode == "L" and th1.size == THUMB
    assert thumbnail(th1).mode == "L"

    gate = ChangeGate(threshold=1.5, heartbeat_s=2.0)
    keep1, changed1, _ = gate.check(im1, 0.0)
    assert keep1 and changed1
    keep2, changed2, _ = gate.check(im1, 0.5)
    assert not keep2 and not changed2
    keep3, changed3, _ = gate.check(im2, 0.6)
    assert keep3 and changed3


# ---------------------------------------------------------------------------
# 6. live.dark_region.dark_rectangle()
# ---------------------------------------------------------------------------

@pytest.mark.parametrize("size", [(400, 300), (2560, 1600)])
def test_dark_rectangle_finds_target_on_small_and_retina_frames(size):
    w, h = size
    rx, ry, rw, rh = w // 3, h // 3, w // 4, h // 4
    jpg = _make_jpeg(size=size, fill=(235, 235, 235), draw_fn=lambda d: d.rectangle((rx, ry, rx + rw, ry + rh), fill=(4, 4, 4)))
    rect = dark_rectangle(Frame(jpg, w, h, 0.0))
    assert rect is not None
    x, y, bw, bh = rect
    assert abs(x - rx) <= w // 32
    assert abs(y - ry) <= h // 32
    assert abs(bw - rw) <= w // 16
    assert abs(bh - rh) <= h // 16


def test_dark_rectangle_detects_narrow_black_box():
    w, h = 1280, 800
    jpg = _make_jpeg(size=(w, h), fill=(240, 240, 240), draw_fn=lambda d: d.rectangle((300, 150, 408, 550), fill=(5, 5, 5)))
    rect = dark_rectangle(Frame(jpg, w, h, 0.0))
    assert rect is not None
    x, y, bw, bh = rect
    assert abs(x - 300) <= 20 and abs(bw - 108) <= 25 and abs(bh - 400) <= 30


def test_dark_rectangle_returns_none_for_ambiguous_or_missing_boxes():
    # No dark box
    jpg_plain = _make_jpeg(size=(800, 600), fill=(240, 240, 240))
    assert dark_rectangle(Frame(jpg_plain, 800, 600, 0.0)) is None

    # Two equal-sized dark boxes -> ambiguous -> None
    def two_boxes(d):
        d.rectangle((50, 100, 250, 300), fill=(5, 5, 5))
        d.rectangle((450, 100, 650, 300), fill=(5, 5, 5))

    jpg_two = _make_jpeg(size=(800, 600), fill=(240, 240, 240), draw_fn=two_boxes)
    assert dark_rectangle(Frame(jpg_two, 800, 600, 0.0)) is None
