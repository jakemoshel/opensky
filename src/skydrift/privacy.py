"""Frame privacy guard for tests and benchmarks against one target app.

With `--target-app`, the client must send only that app's windows at their
screen positions, everything else black. `lit_outside` measures how much of a
frame is lit outside a box around the app, so a run can refuse to continue
when capture is not limited to the target. This is a heuristic check on one
observed frame (a padded box, 2% tolerance), not proof that every frame is
isolated; the enforcement is the client's per-frame window mask.
"""
from __future__ import annotations

import math
import time
from io import BytesIO

from PIL import Image, ImageDraw

LIT = 24  # gray level above which a pixel counts as content
MAX_LIT_OUTSIDE = 0.02
_DRAFT_MIN_PIXELS = 640 * 480


def lit_outside(jpeg: bytes, box: tuple[int, int, int, int]) -> float:
    """Share of lit pixels outside `box` (x0, y0, x1, y1) in frame pixels."""
    with Image.open(BytesIO(jpeg)) as im:
        im.draft("L", im.size)
        g = im if im.mode == "L" else im.convert("L")
        x0, y0, x1, y1 = box
        mask = Image.new("L", g.size, 255)
        ImageDraw.Draw(mask).rectangle((x0, y0, x1, y1), fill=0)
        lit_count = sum(g.histogram(mask=mask)[LIT + 1 :])
        inside = max(0, min(x1, g.width) - max(x0, 0)) * max(0, min(y1, g.height) - max(y0, 0))
        return lit_count / max(1, g.width * g.height - inside)


def box_around(points: list[tuple[int, int, int, int]], margin_x: int = 60, margin_y: int = 80) -> tuple[int, int, int, int]:
    """Box around element rects (x, y, w, h) plus margins for window chrome."""
    return (
        min(p[0] for p in points) - margin_x,
        min(p[1] for p in points) - margin_y,
        max(p[0] + p[2] for p in points) + margin_x,
        max(p[1] + p[3] for p in points) + margin_y,
    )


def _build_mask(
    size: tuple[int, int],
    rects: list[list[int]],
    pad: int = 6,
    scale_from: tuple[int, int] | None = None,
) -> tuple[Image.Image, int]:
    keep = Image.new("L", size, 255)
    draw = ImageDraw.Draw(keep)
    if scale_from is None or scale_from == size:
        for x, y, w, h in rects:
            draw.rectangle((x - pad, y - pad, x + w + pad, y + h + pad), fill=0)
    else:
        sx = size[0] / scale_from[0]
        sy = size[1] / scale_from[1]
        px = math.ceil(pad * sx) + 1
        py = math.ceil(pad * sy) + 1
        for x, y, w, h in rects:
            draw.rectangle(
                (int(x * sx) - px, int(y * sy) - py, math.ceil((x + w) * sx) + px, math.ceil((y + h) * sy) + py),
                fill=0,
            )
    return keep, keep.histogram()[255]


def _lit_outside_mask(g: Image.Image, keep: Image.Image, outside: int) -> float:
    return sum(g.histogram(mask=keep)[LIT + 1 :]) / max(1, outside)


def lit_outside_rects(jpeg: bytes, rects: list[list[int]], pad: int = 6) -> float:
    """Share of lit pixels outside the union of window rects [x, y, w, h]
    (each grown by `pad` px for JPEG bleed at the mask edge)."""
    with Image.open(BytesIO(jpeg)) as im:
        im.draft("L", im.size)
        g = im if im.mode == "L" else im.convert("L")
        return _lit_outside_rects(g, rects, pad)


def _lit_outside_rects(g: Image.Image, rects: list[list[int]], pad: int = 6) -> float:
    keep, outside = _build_mask(g.size, rects, pad)
    return _lit_outside_mask(g, keep, outside)


def _rects(rects) -> list[list[int]]:
    return [list(map(int, r)) for r in rects if isinstance(r, list) and len(r) == 4 and r[2] > 0 and r[3] > 0]


class FrameGuard:
    """Per-frame check installed on a Session: a frame passes only when it
    shows nothing lit outside the target's window rects, which the client's
    AX answer gives in the pixels of one frame size. The capture crop can
    change size (a region switch), so rects are kept per frame size; a frame
    of a size not learned yet is held back (dropped, `unknown` set so the
    session can ask AX again); held frames for more than `max_held_s` in a
    row trip the guard (also checked by `held_too_long`, since held frames
    may stop arriving). A frame that fails the check against known
    rects trips the guard: it and every later frame are refused, and the
    owner (the bench) stops the whole run. Fails closed: no rects means
    nothing passes."""

    def __init__(self, rects: list[list[int]] | None = None, size: tuple[int, int] | None = None, limit: float = 0.005):
        self.by_size: dict[tuple[int, int], list[list[int]]] = {}
        self.unknown: tuple[int, int] | None = None
        self.any_size = _rects(rects or []) if size is None else []  # rects valid for every size (tests)
        self._mask_cache: dict[
            tuple[tuple[int, int], tuple[int, int], tuple[tuple[int, int, int, int], ...]],
            tuple[Image.Image, int],
        ] = {}
        if size is not None:
            self.learn(size, rects or [])
        self.limit = limit
        self.passed = 0
        self.blocked = 0  # failed the check against known rects (trips the guard)
        self.held = 0  # unknown frame size, waiting for rects
        self.held_since: float | None = None  # start of the current run of held frames
        self.max_held_s = 2.0  # held longer than this in a row trips the guard
        self.tripped: str | None = None
        self.worst = 0.0
        self.log: list[tuple[int, int, float, bool]] = []  # (w, h, lit outside, passed), first 64 frames

    def _get_mask(
        self,
        draw_size: tuple[int, int],
        orig_size: tuple[int, int],
        rects: list[list[int]],
    ) -> tuple[Image.Image, int]:
        key = (draw_size, orig_size, tuple(tuple(r) for r in rects))
        cached = self._mask_cache.get(key)
        if cached is not None:
            return cached
        if len(self._mask_cache) >= 16:
            self._mask_cache.clear()
        mask = _build_mask(draw_size, rects, scale_from=orig_size if draw_size != orig_size else None)
        self._mask_cache[key] = mask
        return mask

    def held_too_long(self) -> bool:
        """Trip if the current run of held frames is older than the limit,
        even when no new frame has arrived to notice it."""
        if not self.tripped and self.held_since is not None and time.monotonic() - self.held_since > self.max_held_s:
            self.tripped = f"frames held (unknown size) for over {self.max_held_s:g} s"
        return bool(self.tripped)

    def learn(self, size, rects) -> None:
        if not isinstance(size, (list, tuple)) or len(size) != 2:
            return
        key = (int(size[0]), int(size[1]))
        r = _rects(rects or [])
        self.by_size[key] = r
        for cache_key in [k for k in self._mask_cache if k[1] == key]:
            del self._mask_cache[cache_key]
        if r and self.unknown == key:
            self.unknown = None

    def __call__(self, jpeg: bytes) -> bool:
        if self.tripped:
            self.blocked += 1
            return False
        with Image.open(BytesIO(jpeg)) as im:
            size = im.size
            rects = self.by_size[size] if size in self.by_size else self.any_size
            if rects:
                if size[0] * size[1] >= _DRAFT_MIN_PIXELS:
                    im.draft("L", (max(1, size[0] // 4), max(1, size[1] // 4)))
                else:
                    im.draft("L", size)
                g = im if im.mode == "L" else im.convert("L")
                keep, outside = self._get_mask(g.size, size, rects)
                frac = _lit_outside_mask(g, keep, outside)
                drafted = g.size != size
            else:
                frac = 1.0
                drafted = False
        if drafted and self.limit * 0.25 < frac < self.limit * 2.0:
            with Image.open(BytesIO(jpeg)) as im:
                im.draft("L", size)
                g = im if im.mode == "L" else im.convert("L")
                keep, outside = self._get_mask(g.size, size, rects)
                frac = _lit_outside_mask(g, keep, outside)
        ok = bool(rects) and frac <= self.limit
        if len(self.log) < 64:
            self.log.append((size[0], size[1], round(frac, 4), ok))
        now = time.monotonic()
        if not rects:
            self.unknown = size
            self.held += 1
            if self.held_since is None:
                self.held_since = now
            elif now - self.held_since > self.max_held_s:
                self.tripped = f"frames held (unknown size {size[0]}x{size[1]}) for over {self.max_held_s:g} s"
            return False
        self.held_since = None
        self.worst = max(self.worst, frac)
        if ok:
            self.passed += 1
        else:
            self.blocked += 1
            self.tripped = f"{size[0]}x{size[1]} frame {frac:.2%} lit outside the target's windows"
        return ok


def check(jpeg: bytes, box: tuple[int, int, int, int], limit: float = MAX_LIT_OUTSIDE) -> None:
    frac = lit_outside(jpeg, box)
    if frac > limit:
        raise RuntimeError(f"frame shows content outside the target app ({frac:.1%} lit); refusing to continue")
