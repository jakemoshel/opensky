"""What the user's own words already allow, and what a Return would do.

"search for Naruto videos" and "send hi" already say yes to the Return that
follows the typed words. A second question would only repeat the request.
Otherwise the focused field decides: Return in a search field or an address
bar loads a page, Return in a message box reaches a person.
"""
from __future__ import annotations

import math
import re
from collections import Counter
from difflib import SequenceMatcher

# Apps where Return talks to an AI. Elsewhere a message can reach a person, so it asks.
AI_CHAT_APP_RE = re.compile(r"^(?:t3 code|claude|chatgpt|codex|cursor|windsurf|gemini|perplexity|opencode)\b", re.I)
SEARCH_RE = re.compile(r"\b(?:search|look\s+up|look\s+for|find|google)\b", re.I)
SEND_RE = re.compile(r"\b(?:send|submit|ask|tell|reply|say|message|prompt)\b", re.I)
# A search that also asks for one of these is not only a search.
ACTS_RE = re.compile(
    r"\b(?:send|submit|reply|message|e-?mail|post|publish|comment|tweet|share|buy|order|pay|book|delete|remove)\b", re.I
)
# With one of these in the request, a click on a control without a name may be the one that does it.
COMMITS_RE = re.compile(
    r"\b(?:merge|approve|accept|reject|decline|confirm|deploy|release|install|uninstall|erase|wipe|trash|clear|reset|revoke|"
    r"cancel|close|archive|unsubscribe|subscribe|follow|unfollow|invite|join|leave|donate|transfer|checkout|check\s+out|"
    r"reserve|apply|register|sign\s*(?:up|out)|log\s*out|call|upload)\b", re.I
)
REFUSED_RE = re.compile(
    r"\b(?:don['’]?t|do\s+not|never|not|without|before)\s+(?:\w+\s+){0,2}?"
    r"(?:send|sending|submit|submitting|press|pressing|hit|hitting|enter|search|searching|ask|asking)\b",
    re.I,
)
WORD_RE = re.compile(r"\w+")
SAME_WORD = 0.6  # "hi" and the misheard "high" are 0.67 alike
SHARE_SAID = 0.6  # of the typed words, how many the user said


def was_said(typed: str, request: str) -> bool:
    """True when most of the typed words are in the request, allowing for mishearing."""
    words = WORD_RE.findall(typed.lower())
    if not words:
        return False
    said_set = set(WORD_RE.findall(request.lower()))
    if not said_set:
        return False

    total = len(words)
    word_counts = Counter(words)
    known = 0
    unmatched: list[tuple[str, int]] = []
    for w, count in word_counts.items():
        if w in said_set:
            known += count
        else:
            unmatched.append((w, count))

    if known / total >= SHARE_SAID:
        return True
    if not unmatched:
        return False

    # Process highest-weight unmatched words first so early-exit triggers sooner.
    unmatched.sort(key=lambda item: item[1], reverse=True)

    # Exact length bounds from SequenceMatcher.ratio() <= 2*min(lw,ls)/(lw+ls).
    min_ratio = SAME_WORD / (2.0 - SAME_WORD)
    max_ratio = (2.0 - SAME_WORD) / SAME_WORD
    min_w = min(len(w) for w, _ in unmatched)
    max_w = max(len(w) for w, _ in unmatched)
    lo_global = max(1, int(math.floor(min_w * min_ratio)))
    hi_global = int(math.ceil(max_w * max_ratio))

    bit_id: dict[tuple[str, int], int] = {}

    def _multiset_mask(word: str) -> int:
        mask = 0
        seen: dict[str, int] = {}
        for ch in word:
            occ = seen.get(ch, 0)
            seen[ch] = occ + 1
            key = (ch, occ)
            bit = bit_id.get(key)
            if bit is None:
                bit = 1 << len(bit_id)
                bit_id[key] = bit
            mask |= bit
        return mask

    by_len: dict[int, list[tuple[str, int]]] = {}
    for s in said_set:
        ls = len(s)
        if lo_global <= ls <= hi_global:
            by_len.setdefault(ls, []).append((s, _multiset_mask(s)))

    missed = 0
    for w, count in unmatched:
        lw = len(w)
        lo = max(1, int(math.ceil(lw * min_ratio - 1e-9)))
        hi = int(math.floor(lw * max_ratio + 1e-9))
        w_mask = _multiset_mask(w)
        matched = False
        for ls in range(lo, hi + 1):
            bucket = by_len.get(ls)
            if not bucket:
                continue
            min_overlap = int(math.ceil(SAME_WORD * (lw + ls) / 2.0 - 1e-9))
            for s, s_mask in bucket:
                if (w_mask & s_mask).bit_count() >= min_overlap:
                    if SequenceMatcher(None, w, s).ratio() >= SAME_WORD:
                        matched = True
                        break
            if matched:
                break
        if matched:
            known += count
            if known / total >= SHARE_SAID:
                return True
        else:
            missed += count
            if (total - missed) / total < SHARE_SAID:
                return False
    return known / total >= SHARE_SAID


def asked_for_return(request: str, typed: str, app: str) -> bool:
    """True when `request` asks to search for, or to send an AI app, the words just typed."""
    if not app.strip() or not was_said(typed, request) or REFUSED_RE.search(request):
        return False
    if SEARCH_RE.search(request) and not ACTS_RE.search(request):
        return True
    return bool(SEND_RE.search(request) and AI_CHAT_APP_RE.match(app.strip()))


def is_ai_chat_app(app: str) -> bool:
    return bool(AI_CHAT_APP_RE.match((app or "").strip()))


# ------------------------------------------------------------ the field Return lands in
SEARCH_FIELD_RE = re.compile(
    r"^\s*(?:search|find|filter)\b|\bto\s+search\b|\bsearch\s+(?:bar|box|field|query|terms?)\b|\burl\b|\bweb\s+address\b|"
    r"\baddress\s+(?:and\s+search|bar)\b|\benter\s+address\b", re.I
)
RUNS_COMMANDS_RE = re.compile(r"\b(?:commands?|run|execute)\b", re.I)  # Return runs the picked command there
AI_FIELD_RE = re.compile(r"\b(?:chatgpt|claude|gemini|perplexity|copilot|ask\s+anything)\b", re.I)


def return_may_run(field: dict | None, app: str, typed: str, request: str) -> bool:
    """Is Return harmless in `field`, the focused control the client reports?

    Only asked when no rule settled it, and only for text that was just typed.
    True needs proof: an address bar or another box of the browser itself (no page
    gets that text), a search field, or a prompt box of an AI that the user wants to
    message. Any other field may submit something.
    """
    from .gate import is_browser_app, is_chat_or_mail_app, is_sensitive_app

    if not (app or "").strip() or is_sensitive_app(app) or is_chat_or_mail_app(app) or not typed.strip() or not field:
        return False
    role, label = str(field.get("role") or ""), str(field.get("label") or "")
    if role not in {"AXTextField", "AXComboBox", "AXTextArea", "AXSearchField"} or RUNS_COMMANDS_RE.search(label):
        return False
    if field.get("address_bar") is True or role == "AXSearchField" or SEARCH_FIELD_RE.search(label):
        return True
    if is_browser_app(app) and field.get("in_page") is False:
        return True
    return bool(AI_FIELD_RE.search(label)) and asked_for_return(request, typed, "ChatGPT")


# ------------------------------------------------------------ "send hi in this thread"
_LEADIN = (
    r"^\s*(?:(?:okay|ok|hey|so|now|then|and|please|no|yes|just|can\s+you|could\s+you|would\s+you|will\s+you|"
    r"i\s+(?:want|need)\s+you\s+to|i['’]?d\s+like\s+you\s+to)\b[\s,]*)*"
)
_BOX = r"(?:thread|chat|(?:text\s*)?box|text\s*field|conversation|session)"
_THIS_BOX = rf"(?:this|that)\s+(?:\w+\s+){{0,2}}?{_BOX}"
SEND_HERE_RE = re.compile(
    rf"{_LEADIN}(?:send|submit)\s+(?P<message>\S.*?)\s+(?:(?:in|into|to|on|inside)\s+(?:{_THIS_BOX}|this|here)|here)\s*[.!?]*\s*$",
    re.I,
)
# Said while a text box has focus, these are about the box, not words for it. A box named in
# the middle of a sentence ("tests for the bug we saw in this chat") is part of the words.
ABOUT_THE_BOX_RE = re.compile(
    rf"{_LEADIN}(?:(?:send|submit|type)\b.{{1,80}}?\b(?:in|into|to|inside)\s+{_THIS_BOX}\s*(?:[,.!?]|$|because\b)|"
    rf"(?:in|inside)\s+{_THIS_BOX}\b.{{0,40}}?\b(?:type|write|send|submit|enter)\b)",
    re.I,
)
PRESS_RETURN_RE = re.compile(
    rf"{_LEADIN}(?:press|hit)\s+(?:the\s+)?(?:enter|return)(?:\s+(?:key|button))?(?:\s+(?:now|please|for\s+me))*\s*[.!?]*\s*$", re.I
)
SEND_IT_RE = re.compile(
    rf"{_LEADIN}(?:send|submit)\s+(?:it|this|that|(?:the|this|that|my)\s+(?:message|prompt))(?:\s+(?:now|please|for\s+me))*\s*[.!?]*\s*$", re.I
)
_NO_MESSAGE_RE = re.compile(r"^(?:it|this|that|(?:a|the|this|that|my)\s+(?:message|prompt|text))$", re.I)
HEARD_AS = {"high": "hi", "hai": "hi", "hie": "hi"}  # one-word greetings speech models mishear
MAX_MESSAGE_WORDS = 12


def message_for_here(text: str) -> str | None:
    """The words to send, when `text` only asks to send them in the focused box."""
    m = SEND_HERE_RE.match(text or "")
    if m is None or REFUSED_RE.search(text):
        return None
    message = m.group("message").strip().strip("\"'“”")
    if _NO_MESSAGE_RE.match(message) or re.search(rf"\b{_BOX}\b", message, re.I):
        return None
    introduced = re.match(r"^(?:a|the)\s+message\b", message, re.I)
    # "send the payload to the API here" describes work. It is a prompt, so it is typed as said.
    if not introduced and re.search(r"^(?:the|my|our|an?|all|these|those)\b|\sto\s", message, re.I):
        return None
    message = re.sub(r"^(?:a|the)\s+message\s+(?:saying\s+|that\s+says\s+)?|^(?:an?\s+)(?=\S+\s+message$)|(?<=\S)\s+message$", "",
                     message, flags=re.I).strip(" ,:")
    if not message or len(message.split()) > MAX_MESSAGE_WORDS:
        return None
    return HEARD_AS.get(message.lower(), message)


def spoken_return(text: str, app: str) -> bool:
    """"press enter" anywhere, or "send it" in an AI app: the user presses Return by voice."""
    return bool(PRESS_RETURN_RE.match(text or "") or (is_ai_chat_app(app) and SEND_IT_RE.match(text or "")))


# ------------------------------------------------------------ drags and links
DRAG_RE = re.compile(r"\b(?:select|highlight|drag|resize|draw|crop|rearrange|reorder|slide\s+(?:the|this|it))\b", re.I)
# "draw a face" allows every stroke. "draw a box around it" only points at something,
# and "draw up a contract" is writing.
DRAW_RE = re.compile(
    r"\b(?:draw|sketch|doodle|paint)\b(?!\s+(?:up|from|on\s+(?:my|the)\s+account)\b|\s+\W?\d)"
    r"(?!\s+(?:\w+\s+)?(?:attention|conclusions?|money|cash|funds|salary)\b)(?!\s+(?:a|an|the)\s+(?:\w+\s+)?(?:box|rectangle|circle|line|arrow)\s+"
    r"(?:around|under|over|on|at|to|next)\b)", re.I
)
NO_DRAWING_RE = re.compile(r"\b(?:don['’]?t|do\s+not|never|without|stop)\s+(?:\w+\s+)?(?:draw|sketch|doodle|paint)", re.I)
DRAWING_TOOLS = {
    "selection", "select", "rectangle", "ellipse", "circle", "diamond", "triangle", "arrow", "line", "draw", "pen", "pencil",
    "brush", "marker", "eraser", "hand", "frame", "lasso", "shape", "shapes", "freehand", "sticky note",
}
TOOL_ROLES = {"AXRadioButton", "AXCheckBox", "AXButton", "AXPopUpButton", "AXMenuButton"}
MIN_TOOLS = 5  # an editor with a "Draw" and a "Line" button is not a canvas


def asked_to_draw(request: str) -> bool:
    """With "and email it" in the request the words are not enough: the tools must be on screen."""
    return bool(DRAW_RE.search(request) and not NO_DRAWING_RE.search(request) and not ACTS_RE.search(request))


# "explain this paper", "visually explain that article", "what is this page about"
ABOUT_PAGE_RE = re.compile(
    r"\b(?:explain|summari[sz]e|sum\s+up|draw|sketch|diagram|visuali[sz]e|visually|what|how|why|who|tell\s+me|key|main)\b.*"
    r"\b(?:this|that|the)\s+(?:\w+\s+)?(?:paper|article|page|blog\s+post|essay|thread|document)\b", re.I | re.S
)


def about_this_page(request: str) -> bool:
    return bool(ABOUT_PAGE_RE.search(request or ""))


def shows_canvas(elements) -> bool:
    """True when the controls on screen are the tools of a drawing app (Excalidraw, tldraw, Figma)."""
    tools = set()
    for el in elements or ():
        if not isinstance(el, dict) or el.get("role") not in TOOL_ROLES:
            continue
        name = next((el[k] for k in ("title", "label") if isinstance(el.get(k), str) and el[k].strip()), "")
        tools.add(re.split(r"\s+[—–-]\s+|\s*\(", name.strip().lower())[0])
    return len(tools & DRAWING_TOOLS) >= MIN_TOOLS


# A link with a longer name is mostly a title ("Remove deprecated flag") that opens a page:
# words alone do not make it ask, the decision model still judges the whole name.
LINK_ACTION_RE = re.compile(
    r"^\s*(?:(?:yes|ok(?:ay)?)\b[\s,]*)?(?:(?:delete|remove|cancel|close|submit|complete|publish|post|send|transfer|erase|reset)\s+"
    r"(?:my|this|your|the|all|it|now|payment|money|message|order)\b|confirm\b|unsubscribe\b|(?:accept|approve|agree)\b|"
    r"merge\s+pull\s+request\b|(?:buy|order|pay)\s+(?:(?:it\s+)?(?:now|with|for)\b|\W?\d)|place\s+(?:my|your|the|an)?\s*order\b|"
    r"check\s*out\b|sign\s*out\b|log\s*out\b)", re.I
)


def is_title_link(label: str, role: str) -> bool:
    return role == "AXLink" and len(label.split()) > 2 and not LINK_ACTION_RE.match(label)
