"""Resolve a spoken target ("the search field", "the second result") to a point.

Order, cheapest first:
1. the accessibility tree from the client (zero model cost, a few ms);
2. a grounding model on the newest frame (configurable: Gemini computer use,
   any vision model through a provider spec, or a local MLX/LM Studio server
   through `openai-compatible:` / `lmstudio:`).

The live model never sends raw coordinates it is unsure of: it names the
target and this module finds it.
"""
from __future__ import annotations

import asyncio
import re
import time
from contextlib import nullcontext
from dataclasses import dataclass, replace
from io import BytesIO
from typing import Any, Awaitable, Callable

from ..commands import POINTER, Command, parse_line
from ..decide import base as dq
from ..providers.base import Message
from ..telemetry import model_call
from ..types import Frame

TEXT_ROLES = {"AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"}
BUTTON_ROLES = {"AXButton", "AXMenuButton", "AXPopUpButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXTab", "AXMenuItem"}
ROLE_WORDS: dict[str, set[str]] = {
    "field": TEXT_ROLES,
    "box": TEXT_ROLES,
    "input": TEXT_ROLES,
    "textbox": TEXT_ROLES,
    "searchbox": TEXT_ROLES,
    "bar": TEXT_ROLES,
    "button": BUTTON_ROLES,
    "link": {"AXLink"},
    "checkbox": {"AXCheckBox"},
    "tab": {"AXTab", "AXRadioButton"},
    "menu": {"AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXMenuBarItem"},
}
ORDINALS = {
    "first": 1, "1st": 1, "second": 2, "2nd": 2, "third": 3, "3rd": 3, "fourth": 4, "4th": 4,
    "fifth": 5, "5th": 5, "sixth": 6, "6th": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10,
    "last": -1,
}
STOP = {"the", "a", "an", "on", "in", "of", "to", "at", "for", "please", "that", "this", "it", "one", "item", "element", "named", "called", "labeled", "with", "list", "page", "screen", "window", "click", "open", "press", "tap"}
INTERACTIVE = TEXT_ROLES | BUTTON_ROLES | {"AXCell", "AXRow", "AXMenuBarItem", "AXDisclosureTriangle", "AXImage", "AXStaticText"}
EXACT_INTERACTIVE_ROLES = frozenset({
    "AXButton",
    "AXLink",
    "AXMenuItem",
    "AXTab",
    "AXCheckBox",
    "AXRadioButton",
    "AXTextField",
    "AXSearchField",
    "AXPopUpButton",
    "AXMenuButton",
})
MAX_AX_CHOICES = 40  # elements offered to the decider for one spoken click
MIN_CHOICE_P = 0.5  # a less likely choice is a guess
NONE_OF_THESE = "none of these"
_CONTROL_CHARS = re.compile(r"[\x00-\x1f\x7f]+")
_CAMEL_CASE = re.compile(r"(?<=[a-z])(?=[A-Z])")


def _norm_label(text: str) -> str:
    return " ".join(text.strip().lower().split())


def _sanitize_text(value: Any, max_len: int = 80) -> str:
    if not isinstance(value, str):
        return ""
    cleaned = _CONTROL_CHARS.sub(" ", value)
    cleaned = " ".join(cleaned.split())
    return cleaned[:max_len]


def match_exact(target: str, ax_result: dict[str, Any] | list[dict[str, Any]] | None) -> dict[str, Any] | None:
    """Strict Tier 0 AX matcher.

    Refuses immediately if `ax_result.get("truncated")` is True, checks ONLY
    interactive roles (`EXACT_INTERACTIVE_ROLES`, never `AXStaticText`) and ONLY
    normalized exact equality against `title`, `label`, or `placeholder` (never
    `value`), and requires an exact match count of 1.
    """
    if ax_result is None:
        return None
    if isinstance(ax_result, dict):
        if ax_result.get("truncated") is True:
            return None
        candidates = ax_result.get("elements") or []
    else:
        candidates = ax_result
    want = _norm_label(target)
    if not want:
        return None
    matches: list[dict[str, Any]] = []
    for c in candidates:
        if not isinstance(c, dict):
            continue
        if c.get("role") not in EXACT_INTERACTIVE_ROLES:
            continue
        if c.get("w", 0) <= 0 or c.get("h", 0) <= 0:
            continue
        for key in ("title", "label", "placeholder"):
            val = c.get(key)
            if isinstance(val, str) and val.strip() and _norm_label(val) == want:
                matches.append(c)
                break
    if len(matches) != 1:
        return None
    return matches[0]


def exact_click_command(
    target: str,
    ax_result: dict[str, Any] | list[dict[str, Any]] | None,
    *,
    app: str = "",
) -> Command | None:
    """Resolve `target` with `match_exact` into a label-annotated `click` Command."""
    c = match_exact(target, ax_result)
    if c is None:
        return None
    x = int(c["x"] + c["w"] / 2)
    y = int(c["y"] + c["h"] / 2)
    label = next(
        (str(c[k]).strip() for k in ("title", "label", "placeholder") if isinstance(c.get(k), str) and c[k].strip()),
        target.strip(),
    )
    role = str(c.get("role") or "")
    app_name = app or (str(ax_result.get("app") or "") if isinstance(ax_result, dict) else "") or str(c.get("app") or "")
    return Command(
        "click",
        {"x": x, "y": y, "button": "left", "count": 1},
        raw=f"click {x} {y}",
        target_label=label,
        role=role,
        app=app_name,
    )


def words(text: str) -> list[str]:
    out = []
    for w in re.findall(r"[a-z0-9]+", text.lower()):
        out.append(w[:-1] if len(w) > 3 and w.endswith("s") and not w.endswith("ss") else w)
    return out


@dataclass
class Found:
    x: int
    y: int
    label: str
    via: str  # "ax" | "grounder:<name>"
    ms: float
    score: float = 1.0
    role: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {"x": self.x, "y": self.y, "label": self.label, "via": self.via, "ms": round(self.ms, 1)}


def candidate_text(c: dict) -> str:
    return " ".join(str(c.get(k) or "") for k in ("title", "label", "placeholder", "id", "value"))


def describe(c: dict) -> str:
    name = next((c[k] for k in ("title", "label", "placeholder", "id") if c.get(k)), "")
    return f"{c.get('role', '')} '{name}'".strip()


def score_candidate(target_words: list[str], roles: set[str] | None, c: dict) -> float:
    cw = set(words(candidate_text(c)))
    if not target_words:
        s = 0.6 if roles else 0.0
    else:
        hit = sum(1 for w in target_words if w in cw or any(x.startswith(w) or w.startswith(x) for x in cw if len(x) > 2))
        s = hit / len(target_words)
    role = c.get("role", "")
    if roles:
        s = s + 0.3 if role in roles else s * 0.5
    if role == "AXStaticText":
        s *= 0.8
    elif role not in INTERACTIVE:
        s *= 0.6
    if c.get("w", 1) <= 0 or c.get("h", 1) <= 0:
        s = 0.0
    return min(s, 1.0)


def match_ax(target: str, candidates: list[dict], threshold: float = 0.5) -> tuple[dict, float] | None:
    """Best AX candidate for a description, with ordinals ("second result")."""
    toks = words(target)
    ordinal = next((ORDINALS[t] for t in toks if t in ORDINALS), None)
    roles: set[str] | None = None
    for t in toks:
        if t in ROLE_WORDS:
            roles = (roles or set()) | ROLE_WORDS[t]
    content = [t for t in toks if t not in STOP and t not in ORDINALS and t not in ROLE_WORDS]
    scored = [(score_candidate(content, roles, c), c) for c in candidates]
    scored = [(s, c) for s, c in scored if s > 0]
    if not scored:
        return None
    best = max(s for s, _ in scored)
    if best < threshold:
        return None
    if ordinal is None:
        s, c = max(scored, key=lambda sc: (sc[0], -sc[1].get("y", 0)))
        return c, s
    # Ordinals: among good matches, keep the most common role (rows of
    # results rather than the heading that also says "results"), then count
    # in reading order.
    group = [(s, c) for s, c in scored if s >= best - 0.15]
    counts: dict[str, int] = {}
    for _, c in group:
        counts[c.get("role", "")] = counts.get(c.get("role", ""), 0) + 1
    role = max(counts, key=lambda r: (counts[r], r in INTERACTIVE and r != "AXStaticText"))
    group = sorted((c for _, c in group if c.get("role", "") == role), key=lambda c: (round(c.get("y", 0) / 8), c.get("x", 0)))
    if not group:
        return None
    i = len(group) - 1 if ordinal == -1 else ordinal - 1
    if i >= len(group):
        return None
    return group[i], best


def _reading_order(c: dict) -> tuple:
    return round(c.get("y", 0) / 8), c.get("x", 0)


def ax_choices(target: str, elements: list) -> list[dict]:
    """The visible elements to choose from, in reading order. When there are too
    many, those sharing words with `target` stay first, then those with a name."""
    usable = [c for c in elements if isinstance(c, dict) and c.get("w", 0) > 0 and c.get("h", 0) > 0]
    if len(usable) > MAX_AX_CHOICES:
        spoken = set(words(target))
        wanted = spoken - STOP or spoken  # "click open" names a button called Open

        def relevance(c: dict) -> tuple:
            name = " ".join(_sanitize_text(c.get(k), 80) for k in ("title", "label", "placeholder", "id")).strip()
            return -len(wanted.intersection(words(name))), not name, _reading_order(c)

        usable = sorted(usable, key=relevance)[:MAX_AX_CHOICES]
    return sorted(usable, key=_reading_order)


def spoken_name(c: dict) -> str:
    """An element as people say it: "Reply button", "Search text field"."""
    name = next((n for k in ("title", "label", "placeholder", "id", "value") if (n := _sanitize_text(c.get(k)))), "")
    role = _CAMEL_CASE.sub(" ", _sanitize_text(c.get("role"), 40).removeprefix("AX")).lower()
    return f"{name} {role}".strip()


def can_choose(decider) -> bool:
    """False for a decider that would only guess. The built-in rules count
    shared words, so they would pick a wrong but similar button."""
    name = getattr(decider, "name", "")
    if decider is None or name == "local":
        return False
    script = getattr(decider, "answers", None)
    return not (name == "fake" and isinstance(script, dict) and "target" not in script)


async def choose_element(
    decider, target: str, elements: list, *, timeout_s: float, frame: Frame | None = None,
    log: Callable[..., None] | None = None,
) -> dict | None:
    """The element `target` means, picked by the decider from a sanitized list.
    None when it is unsure, fails or finds none. When logging is enabled, record
    only actual visual decisions and a fixed outcome code, not the raw inputs.
    """
    usable = ax_choices(target, elements)
    if not usable or not can_choose(decider):
        return None
    # Numbered in reading order, so every option is distinct.
    options = [f"{i}. {spoken_name(c)}".strip() for i, c in enumerate(usable, 1)] + [NONE_OF_THESE]
    question = dq.click_target(options)
    request = f"User request: click {_sanitize_text(target, 200)}"
    try:
        kwargs = {}
        if frame is not None:
            if len(usable) > 12:
                # Dense markers would obscure the controls the model must see.
                return None
            options = [f"marker {i}" for i in range(1, len(usable) + 1)] + [NONE_OF_THESE]
            question = dq.Question(
                "target", "choice",
                "Which numbered rectangle contains the described control? Choose its marker number. "
                "Pick None of these if the described control is absent.",
                options=options,
            )
            request = f"Locate {_sanitize_text(target, 200)}."
            kwargs["images"] = [mark_ax_candidates(frame, usable)]
    except Exception:
        return None

    # Keep raw URLs and provider error strings out of the local model history.
    trace = (
        model_call(log, "Vision decider", "screen_target", base_url=getattr(decider, "base_url", ""), image_count=1)
        if log is not None and frame is not None else nullcontext()
    )
    with trace as call:
        try:
            answers = await asyncio.wait_for(decider.decide([question], text=request, **kwargs), timeout_s)
        except TimeoutError:
            if call is not None:
                call.fallback_reason = "timed_out"
            return None
        except Exception:
            if call is not None:
                call.fallback_reason = "unavailable"
            return None
        a = answers[0] if answers else None
        if a is None or a.choice not in options[:-1]:
            if call is not None:
                call.fallback_reason = "no_answer" if a is None else "no_match"
            return None
        p = (a.probabilities or {}).get(a.choice, a.confidence)
        if (frame is not None and (p is None or p < 0.7)) or (p is not None and p < MIN_CHOICE_P):
            if call is not None:
                call.fallback_reason = "low_confidence"
            return None
        return usable[options.index(a.choice)]


def mark_ax_candidates(frame: Frame, candidates: list[dict]) -> Frame:
    """Make a local-only screenshot copy with numbered candidate outlines."""
    from PIL import Image, ImageDraw, ImageFont

    with Image.open(BytesIO(frame.jpeg)) as image:
        marked = image.convert("RGB")
    draw = ImageDraw.Draw(marked)
    font = ImageFont.load_default(size=18)
    for i, candidate in enumerate(candidates, 1):
        x, y, w, h = (candidate[key] for key in ("x", "y", "w", "h"))
        draw.rectangle((x, y, x + w - 1, y + h - 1), outline="#22d3ee", width=2)
        text = str(i)
        width = int(draw.textlength(text, font=font)) + 8
        badge_x = max(0, min(x + 2, marked.width - width))
        badge_y = max(0, min(y + 2, marked.height - 24))
        draw.rectangle((badge_x, badge_y, badge_x + width, badge_y + 24), fill="black")
        draw.text((badge_x + 4, badge_y + 1), text, fill="white", font=font)
    jpeg = BytesIO()
    marked.save(jpeg, format="JPEG", quality=85)
    return replace(frame, jpeg=jpeg.getvalue())


class ProviderGrounder:
    """Ask a vision model for one `click X Y` line on the newest frame.

    Works with `gemini-computer-use:<model>` (native computer-use actions on
    a 0-999 grid, mapped back to frame pixels by the adapter), any provider
    that takes images, and local servers (MLX via `mlx_vlm.server` or LM
    Studio) through `openai-compatible:` / `lmstudio:` specs.
    """

    def __init__(self, spec: str, config):
        from ..providers import get_provider

        self.spec = spec
        self.provider = get_provider(spec, config)
        self.name = spec
        self.calls = 0
        self.input_tokens = 0
        self.output_tokens = 0

    async def locate(self, target: str, frame: Frame) -> tuple[int, int] | None:
        from ..commands import GRID, NORM1000, coordinate_space, grid_to_frame, seen_size

        grid = coordinate_space(self.provider) == NORM1000  # e.g. Gemini models point on a 0-1000 grid
        seen = seen_size(self.provider, frame.width, frame.height)
        units = (f"on a 0-{GRID} grid (0 0 top-left, {GRID} {GRID} bottom-right)" if grid
                 else f"in screenshot pixels (the screenshot is {seen[0]}x{seen[1]})")
        prompt = (
            f"Click the center of: {target}.\n"
            f"Reply with exactly one line `click X Y` {units}, or `say \"not found\"` if it is not visible."
        )
        msgs = [Message("system", "You are a GUI grounding model. Output one command line only."), Message("user", prompt)]
        text = ""
        self.calls += 1
        async for chunk in self.provider.stream(msgs, images=[frame], max_tokens=60):
            text += chunk
        t = getattr(self.provider, "timing", None)
        self.input_tokens += getattr(t, "input_tokens", 0) or 0
        self.output_tokens += getattr(t, "output_tokens", 0) or 0
        for line in text.splitlines():
            if grid:
                p = parse_line(line, width=GRID + 1, height=GRID + 1)
                p = grid_to_frame(p, frame.width, frame.height) if isinstance(p, Command) else p
            else:
                p = parse_line(line, width=seen[0], height=seen[1])
                p = grid_to_frame(p, frame.width, frame.height, seen) if isinstance(p, Command) else p
            if isinstance(p, Command) and p.verb in POINTER and "x" in p.args:
                return int(p.args["x"]), int(p.args["y"])
        return None


AxQuery = Callable[[], Awaitable[list[dict] | None]]


class Resolver:
    """Tiers: AX fuzzy match (free, ms) -> a choice question over the numbered
    AX table (Decisions API, text only) -> pixel grounder on the frame."""

    def __init__(
        self,
        ax_query: AxQuery | None,
        grounder: ProviderGrounder | None,
        frame: Callable[[], Frame | None],
        chooser=None,
    ):
        self.ax_query = ax_query
        self.grounder = grounder
        self.frame = frame
        self.chooser = chooser  # a Decider; None disables the choice tier
        self.stats = {"ax": 0, "ax_choice": 0, "grounder": 0, "miss": 0}

    def _found(self, c: dict, via: str, t0: float, score: float) -> Found:
        return Found(
            int(c["x"] + c["w"] / 2), int(c["y"] + c["h"] / 2), describe(c), via,
            (time.perf_counter() - t0) * 1000, score, c.get("role", ""),
        )

    async def find(self, target: str, *, wait_s: float = 1.5) -> Found | None:
        """AX first (retrying briefly: the element may be about to appear),
        then the grounder."""
        t0 = time.perf_counter()
        deadline = t0 + wait_s
        cands: list[dict] | None = None
        while self.ax_query is not None:
            cands = await self.ax_query()
            if cands is None:  # client cannot answer AX queries
                break
            m = match_ax(target, cands)
            if m:
                c, s = m
                self.stats["ax"] += 1
                return self._found(c, "ax", t0, s)
            if time.perf_counter() >= deadline:
                break
            await asyncio.sleep(0.25)
        if cands and self.chooser is not None:
            c = await choose_element(self.chooser, target, cands, timeout_s=6.0)
            if c is not None:
                self.stats["ax_choice"] += 1
                return self._found(c, "ax+choice", t0, 0.8)
        frame = self.frame()
        if self.grounder is not None and frame is not None:
            try:
                pt = await asyncio.wait_for(self.grounder.locate(target, frame), 15)
            except Exception:
                pt = None
            if pt:
                self.stats["grounder"] += 1
                return Found(pt[0], pt[1], target, f"grounder:{self.grounder.name}", (time.perf_counter() - t0) * 1000, 0.7)
        self.stats["miss"] += 1
        return None
