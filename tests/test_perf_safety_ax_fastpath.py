"""Equivalence, mutation-safety, and bounded-cache regression tests for
was_said(), indexed AX tree matching, and cached FastPath.apply_preferences().
"""
from __future__ import annotations

import gc
import random
import re
import weakref
from difflib import SequenceMatcher

import pytest

from skydrift.fastpath import FastPath
from skydrift.live import resolve
from skydrift.live.resolve import (
    EXACT_INTERACTIVE_ROLES,
    INTERACTIVE,
    MAX_AX_CHOICES,
    ORDINALS,
    ROLE_WORDS,
    STOP,
    _AX_INDEX_CACHE,
    _AX_INDEX_CACHE_MAX,
    _norm_label,
    _reading_order,
    _sanitize_text,
    ax_choices,
    match_ax,
    match_exact,
    score_candidate,
    words,
)
from skydrift.safety.request import SAME_WORD, SHARE_SAID, WORD_RE, was_said


# ---------------------------------------------------------------------------
# Naive reference implementations (exact originals prior to optimization)
# ---------------------------------------------------------------------------

def _ref_was_said(typed: str, request: str) -> bool:
    said = WORD_RE.findall(request.lower())
    w_list = WORD_RE.findall(typed.lower())
    known = sum(any(SequenceMatcher(None, w, s).ratio() >= SAME_WORD for s in said) for w in w_list)
    return bool(w_list) and known / len(w_list) >= SHARE_SAID


def _ref_match_exact(target: str, ax_result):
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
    matches = []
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
    return matches[0] if len(matches) == 1 else None


def _ref_match_ax(target: str, candidates: list[dict], threshold: float = 0.5):
    toks = words(target)
    ordinal = next((ORDINALS[t] for t in toks if t in ORDINALS), None)
    roles = None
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


def _ref_ax_choices(target: str, elements: list) -> list[dict]:
    usable = [c for c in elements if isinstance(c, dict) and c.get("w", 0) > 0 and c.get("h", 0) > 0]
    if len(usable) > MAX_AX_CHOICES:
        spoken = set(words(target))
        wanted = spoken - STOP or spoken

        def relevance(c: dict) -> tuple:
            name = " ".join(_sanitize_text(c.get(k), 80) for k in ("title", "label", "placeholder", "id")).strip()
            return -len(wanted.intersection(words(name))), not name, _reading_order(c)

        usable = sorted(usable, key=relevance)[:MAX_AX_CHOICES]
    return sorted(usable, key=_reading_order)


def _ref_apply_preferences(fp: FastPath, text: str) -> str:
    if not fp.preferences or fp.is_preference(text):
        return text
    out = text
    for trigger, meaning in fp.preferences.items():
        pattern = re.compile(rf"(?<!\w){re.escape(trigger)}(?!\w)", re.I)
        out = pattern.sub(lambda _: meaning, out)
    return out


# ---------------------------------------------------------------------------
# 1. was_said() tests
# ---------------------------------------------------------------------------

def test_was_said_edge_cases():
    cases = [
        ("", ""),
        ("", "hello world"),
        ("hello", ""),
        ("!!!", "???"),
        ("hi", "high"),
        ("hi hi hi nope", "high"),
        ("aaaa", "aaab"),
        ("aaa", "aaaaa"),
        ("bookkeeper", "bookeeper"),
        ("café résumé", "cafe resumé"),
        ("abc def ghi jkl mno", "abc def ghi"),
        ("abc def ghi jkl mno", "abc def"),
        ("same same same other other", "same"),
    ]
    for typed, req in cases:
        assert was_said(typed, req) == _ref_was_said(typed, req), (typed, req)


def test_was_said_randomized_equivalence():
    rng = random.Random(12345)
    alphabet = "abcde012_"
    for _ in range(300):
        n_req = rng.randint(0, 20)
        n_typed = rng.randint(0, 15)
        req_words = ["".join(rng.choices(alphabet, k=rng.randint(1, 8))) for _ in range(n_req)]
        typed_words = []
        for _ in range(n_typed):
            if req_words and rng.random() < 0.35:
                base = rng.choice(req_words)
                if rng.random() < 0.5:
                    typed_words.append(base)
                else:
                    # mutate 1-2 chars to probe near-SAME_WORD boundary
                    chars = list(base)
                    chars[rng.randrange(len(chars))] = rng.choice(alphabet)
                    typed_words.append("".join(chars))
            else:
                typed_words.append("".join(rng.choices(alphabet, k=rng.randint(1, 8))))
        typed = " ".join(typed_words)
        req = " ".join(req_words)
        assert was_said(typed, req) == _ref_was_said(typed, req), (typed, req)


# ---------------------------------------------------------------------------
# 2. AX matching tests
# ---------------------------------------------------------------------------

def _make_random_ax(n: int, seed: int) -> list[dict]:
    rng = random.Random(seed)
    roles = ["AXButton", "AXLink", "AXStaticText", "AXTextField", "AXGroup", "AXCheckBox", "AXRow"]
    vocab = ["save", "submit", "search", "open", "settings", "publish", "pub", "publisher", "go", "ok", "tab", "profile"]
    out = []
    for i in range(n):
        w1 = rng.choice(vocab)
        w2 = rng.choice(vocab)
        out.append({
            "role": rng.choice(roles),
            "title": f"{w1} {w2}" if rng.random() < 0.6 else "",
            "label": f"{w1} {w2}" if rng.random() < 0.4 else (w2 if rng.random() < 0.4 else ""),
            "placeholder": f"enter {w1}" if rng.random() < 0.2 else "",
            "id": f"id_{i}" if rng.random() < 0.5 else "",
            "value": f"val {w1}" if rng.random() < 0.3 else "",
            "x": rng.randint(0, 1000),
            "y": rng.randint(0, 800),
            "w": 0 if rng.random() < 0.05 else rng.randint(10, 200),
            "h": 0 if rng.random() < 0.05 else rng.randint(10, 60),
        })
    return out


def test_ax_randomized_equivalence():
    targets = [
        "save",
        "save submit",
        "publish button",
        "pub",
        "second save button",
        "last search field",
        "button",
        "click open",
        "save save",
        "nonexistent xyzzy",
        "go",
    ]
    for size in (0, 1, 8, 50, 120):
        els = _make_random_ax(size, seed=size + 7)
        snap = {"app": "TestApp", "truncated": False, "elements": els}
        for target in targets:
            assert match_exact(target, snap) == _ref_match_exact(target, snap)
            assert match_exact(target, els) == _ref_match_exact(target, els)
            assert match_ax(target, els) == _ref_match_ax(target, els)
            assert match_ax(target, els, threshold=0.2) == _ref_match_ax(target, els, threshold=0.2)
            assert ax_choices(target, els) == _ref_ax_choices(target, els)
        # Non-list iterable fallback
        els_tuple = tuple(els)
        assert match_exact("save", els_tuple) == _ref_match_exact("save", els_tuple)
        assert match_ax("save button", els_tuple) == _ref_match_ax("save button", els_tuple)
        assert ax_choices("save button", els_tuple) == _ref_ax_choices("save button", els_tuple)


def test_ax_inplace_mutation_safety():
    # Small list: append, pop, and in-place dict field mutation
    els = [
        {"role": "AXButton", "title": "Save", "x": 10, "y": 10, "w": 60, "h": 24},
        {"role": "AXButton", "title": "Cancel", "x": 80, "y": 10, "w": 60, "h": 24},
    ]
    assert match_exact("Save", els) is els[0]
    assert match_exact("Delete", els) is None

    # Mutate list in place (append)
    els.append({"role": "AXButton", "title": "Delete", "x": 150, "y": 10, "w": 60, "h": 24})
    assert match_exact("Delete", els) is els[2]
    assert match_ax("delete button", els)[0] is els[2]

    # Mutate element dict in place
    els[0]["title"] = "Submit"
    assert match_exact("Save", els) is None
    assert match_exact("Submit", els) is els[0]
    assert match_ax("submit button", els)[0] is els[0]

    # Large list: in-place mutation of a matched middle element is caught and rebuilt
    big = _make_random_ax(100, seed=99)
    big[50] = {"role": "AXButton", "title": "UniqueMiddle", "label": "", "placeholder": "", "x": 10, "y": 10, "w": 80, "h": 30}
    assert match_exact("UniqueMiddle", big) is big[50]
    big[50]["title"] = "RenamedMiddle"
    assert match_exact("UniqueMiddle", big) is None
    assert match_exact("RenamedMiddle", big) is big[50]


def test_ax_cache_bounded_no_memory_leak():
    _AX_INDEX_CACHE.clear()
    refs = []

    class _TrackedDict(dict):
        pass

    for i in range(1000):
        el = _TrackedDict(role="AXButton", title=f"Btn {i}", x=10, y=10, w=80, h=30)
        if i < 500:
            refs.append(weakref.ref(el))
        snap = [el]
        assert match_exact(f"Btn {i}", snap) is el
        assert match_ax(f"Btn {i}", snap)[0] is el
        assert len(ax_choices(f"Btn {i}", snap)) == 1

    assert len(_AX_INDEX_CACHE) <= _AX_INDEX_CACHE_MAX
    gc.collect()
    alive = sum(1 for r in refs if r() is not None)
    assert alive == 0, f"Expected early snapshots to be GC'd, found {alive} still alive"


# ---------------------------------------------------------------------------
# 3. FastPath.apply_preferences() tests
# ---------------------------------------------------------------------------

def test_apply_preferences_equivalence_and_cache_invalidation():
    # Fast combined path (non-overlapping, non-chaining)
    fp = FastPath()
    for i in range(25):
        fp.preferences[f"phrase{i} trigger"] = rf"rep{i}\value\1"
    for text in (
        "open phrase0 trigger and PHRASE24 TRIGGER now",
        "no matching triggers here",
        "whenever I say phrase0 trigger, mean something else",
        "xphrase0 trigger should not match inside word",
    ):
        assert fp.apply_preferences(text) == _ref_apply_preferences(fp, text)
    assert fp._preferences_cache is not None
    assert fp._preferences_cache[1] is not None  # combined regex fast path active

    # Direct mutation invalidates cache
    fp.preferences["phrase0 trigger"] = "updated"
    assert fp.apply_preferences("say phrase0 trigger") == "say updated"
    del fp.preferences["phrase0 trigger"]
    assert fp.apply_preferences("say phrase0 trigger") == "say phrase0 trigger"

    # Overlapping triggers (fallback preserves exact sequential semantics)
    fp_overlap = FastPath()
    fp_overlap.preferences["foo"] = "bar"
    fp_overlap.preferences["foo bar"] = "baz"
    assert fp_overlap.apply_preferences("foo bar") == _ref_apply_preferences(fp_overlap, "foo bar") == "bar bar"

    # Proper prefix/suffix overlap across multi-word triggers
    fp_ps = FastPath()
    fp_ps.preferences["open chrome"] = "launch browser"
    fp_ps.preferences["chrome tab"] = "window pane"
    assert fp_ps.apply_preferences("open chrome tab") == _ref_apply_preferences(fp_ps, "open chrome tab")

    # Chained replacement (fallback preserves exact sequential semantics)
    fp_chain = FastPath()
    fp_chain.preferences["alpha"] = "beta"
    fp_chain.preferences["beta"] = "gamma"
    assert fp_chain.apply_preferences("say alpha") == _ref_apply_preferences(fp_chain, "say alpha") == "say gamma"

    # Replacement completing a later multi-word trigger with neighboring words
    fp_neighbor = FastPath()
    fp_neighbor.preferences["foo"] = "open"
    fp_neighbor.preferences["open chrome"] = "launch browser"
    assert fp_neighbor.apply_preferences("foo chrome") == _ref_apply_preferences(fp_neighbor, "foo chrome") == "launch browser"

    # Non-word boundary punctuation trigger
    fp_punct = FastPath()
    fp_punct.preferences["c++"] = "cpp"
    assert fp_punct.apply_preferences("write c++ code") == _ref_apply_preferences(fp_punct, "write c++ code")

    # Unicode case-folding mismatches (e.g. İ -> i\u0307, ſ -> s) must never raise KeyError
    fp_unicode = FastPath()
    fp_unicode.preferences["Istanbul"] = "IST"
    fp_unicode.preferences["set"] = "configure"
    assert fp_unicode.apply_preferences("fly to İstanbul") == _ref_apply_preferences(fp_unicode, "fly to İstanbul") == "fly to IST"
    assert fp_unicode.apply_preferences("please ſet volume") == _ref_apply_preferences(fp_unicode, "please ſet volume") == "please configure volume"
