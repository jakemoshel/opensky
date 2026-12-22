"""Safety gate: allow / confirm / deny every command before it runs.

Order of checks:
1. Hard deny rules (dangerous shell text, typing into a terminal like `sudo`).
2. Always-confirm rules (key combos that delete or quit).
3. Decider `risk` score for mutating commands, with a timeout; the offline
   heuristic answers if the decider is slow or fails. Dictation into a focused
   text field skips this step: its words are prose, and nothing is submitted.
A low risk score never overrides rules 1-2.

In dry-run nothing is injected, so `confirm` verdicts are reported as
"would ask" and the run continues. In live mode the user is asked in the
terminal and a missing answer counts as "no".
"""
from __future__ import annotations

import asyncio
import re
import time
from dataclasses import dataclass
from typing import Awaitable, Callable

from ..commands import Command, validate_app_name, validate_url
from ..decide import base as q
from ..decide.base import Answer, Decider
from ..decide.local import LocalDecider
from ..types import Frame
from .request import ACTS_RE, COMMITS_RE, DRAG_RE, asked_for_return, asked_to_draw, is_title_link, spoken_return, was_said

_PIPE_INTERPRETERS = (
    r"(?:(?:/[^\s|]*/)?(?:env\s+)?)?"
    r"(?:(?:ba|z|da|k)?sh|python\d*(?:\.\d+)?|node|perl|ruby|php|osascript)\b"
)
# `rm` with a recursive flag anywhere among its arguments: -rf, -r -f, -R, --recursive.
# Arguments stop at a line end or ; | &, so a flag of the next command does not count.
# A raw `type` line writes a line break as \n, so "rm" may follow that "n" directly.
_RECURSIVE_RM = (
    r"(?:\b|(?<=\\[nt]))rm(?:(?:[ \t]|\\\n)+[^\s;|&]+)*?(?:[ \t]|\\\n)+(?:-[a-z]*r[a-z]*|--r[a-z]*)\b"
)
DENY_TEXT = re.compile(
    rf"({_RECURSIVE_RM}|\bsudo\b|\bmkfs\b|\bdd\s+if=|:\(\)\s*\{{|"
    rf"(?:curl|wget)[^|]*\|\s*{_PIPE_INTERPRETERS}|\bdiskutil\s+erase|csrutil\s+disable)",
    re.I,
)
# Covers every word LocalDecider.RISKY flags (DENY_TEXT has the shell ones), so a
# decider that scores a button low never drops a confirmation the built-in rules ask for.
RISKY_LABEL = re.compile(
    r"\b(delete|deleting|remove|removing|erase|erasing|trash|send|sent|sending|"
    r"submit|submitting|buy|buying|purchase|purchasing|pay|paying|payment|checkout|check\s+out|"
    r"order|transfer|transferring|wire|wiring|publish|publishing|post|posting|comment|tweet|tweeting|"
    r"confirm|unsubscribe|unsubscribing|uninstall|uninstalling|format|formatting|quit|reset|resetting|"
    r"merging|merge\s+(?:pull\s+request|pr)|(?:squash|rebase|approve)\s+and\s+merge|"
    r"merge\s+when\s+ready|auto[\s-]merge|(?:create|close)\s+pull\s+request|"
    r"drop\s+table|permanently|sign\s*out|log\s*out)\b",
    re.I,
)
# Focusing a comment input placeholder ("Add a comment", "Add your comment here...", "Leave a comment",
# "Write a comment...") opens the editor without publishing anything; actual submit buttons ("Comment",
# "Add Comment", "Post Comment", "Submit") still match RISKY_LABEL and ask confirmation.
SAFE_COMMENT_PROMPT_RE = re.compile(
    r"^\s*(?:add|leave|write)\s+(?:a|your)\s+comment(?:\s+here)?\s*[.…]*\s*$",
    re.I,
)
_COMMENT_ONLY_RE = re.compile(
    r"^\s*(?:(?:add|leave|write)\s+(?:a|your)\s+)?comment(?:\s+(?:box|field|here))?\s*[.…]*\s*$",
    re.I,
)
# A bare "Formatting" toolbar/menu button opens text styling controls (Notes, Docs, Mail);
# destructive labels like "Formatting disk" or "Confirm formatting" still match RISKY_LABEL.
_SAFE_FORMATTING_LABEL_RE = re.compile(r"^\s*formatting\s*$", re.I)

# Controls that only show, sort, play or close something. The whole name has to match,
# apart from a count ("Files changed 8"), so "Close account" and "Order now" still ask.
# The decision model is not asked: it scores many of these above the threshold.
_COUNT = r"\(?\d[\d,.]*[km]?\+?\)?"
HARMLESS_LABEL_RE = re.compile(
    rf"(?:{_COUNT} )?(?:"
    r"files changed|conversation|commits|checks|issues|actions|code|releases|pull requests|"
    r"subscriptions|drafts|(?:order|post) history|view posts?|"
    r"(?:order|sort) by:? (?:date|name|size|type|kind|time|price|relevance|popularity|rating|newest|oldest|latest)|"
    r"reset zoom|play|pause|mute|unmute|close(?: tab)?|dismiss|save"
    rf")(?: {_COUNT})?",
    re.I,
)
# Verbs on short button names that the decision model scores too low to ask about.
_ACTION_LABEL_RE = re.compile(
    r"^\s*(?:approve|subscribe|vote|donate|accept|deploy|allow|grant|authorize|leave|revoke|"
    r"archive\s+\w|cancel\s+\w|replace\s*$|clear\s+(?:all|history|browsing|data|cookies|chat|messages)|"
    r"book\s+now|reserve|place\s+\w|sign\s+(?!in\b|up\b)\w|apply\s+now|retweet|repost|invite|decline|install|restart|"
    r"unlink|hang\s+up|call\s*$|end\s+(?:call|meeting)|close\s+(?:issue|account))",
    re.I,
)
# Names that say nothing about what the control does: only the request can tell.
_VAGUE_LABEL_RE = re.compile(
    r"^\s*(?:yes|ok(?:ay)?|continue|proceed|done|next|finish|apply|go|(?:i\s+)?agree|enter|return|button|"
    r"arrow[\s-]?up|up[\s-]?arrow)?\s*$",
    re.I,
)
BARE_RETURN = "bare return outside search field"
PRESSABLE_ROLES = {"AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXTab"}
FINDER = {"finder", "com.apple.finder"}
NAMELESS_LIMIT = 0.85  # any point on the screen scores up to 0.8, so only a sure model asks
NAMED_MARGIN = 0.15  # a harmless name such as "Priya Sharma" scores up to 0.15 over the threshold
MENU_ROLES = frozenset({"AXMenuItem", "AXMenuBarItem"})


def is_harmless_label(label: str, role: str = "") -> bool:
    """True if a control with exactly this name needs no question."""
    words = label.strip()
    if role in MENU_ROLES and words.lower() == "format":
        return True  # the Format menu; a "Format" button can erase a disk
    return bool(HARMLESS_LABEL_RE.fullmatch(words))


def is_risky_label(label: str, role: str = "") -> bool:
    """True if clicking a control with `label` (and optional AX `role`) is risky."""
    if not label:
        return False
    if is_harmless_label(label, role) or SAFE_COMMENT_PROMPT_RE.match(label) or _SAFE_FORMATTING_LABEL_RE.match(label):
        return False
    if role in TEXT_FIELD_ROLES and _COMMENT_ONLY_RE.match(label) or is_title_link(label, role):
        return False
    if _ACTION_LABEL_RE.match(label) and len(label.split()) <= 4:
        return True
    return bool(RISKY_LABEL.search(label))
# Focused roles the client reports as text fields (AXNode.textRoles in AX.swift).
# A password field reports AXSecureTextField, so it is not one of them.
TEXT_FIELD_ROLES = frozenset({"AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"})
SENSITIVE_TYPE_APPS = frozenset({
    "terminal",
    "iterm2",
    "warp",
    "ghostty",
    "alacritty",
    "kitty",
    "wezterm",
    "hyper",
    "system settings",
    # A session's target app may be named by bundle id.
    "com.apple.terminal",
    "com.googlecode.iterm2",
    "dev.warp.warp-stable",
    "com.mitchellh.ghostty",
    "org.alacritty",
    "net.kovidgoyal.kitty",
    "com.github.wez.wezterm",
    "co.zeit.hyper",
    "com.apple.systempreferences",
})
CHAT_OR_MAIL_APPS = frozenset({
    "mail",
    "apple mail",
    "com.apple.mail",
    "messages",
    "imessage",
    "com.apple.mobilesms",
    "slack",
    "com.tinyspeck.slackmacgap",
    "discord",
    "com.hnc.discord",
    "whatsapp",
    "net.whatsapp.whatsapp",
    "telegram",
    "ru.keepcoder.telegram",
    "signal",
    "org.whispersystems.signal-desktop",
    "outlook",
    "microsoft outlook",
    "com.microsoft.outlook",
    "spark",
    "superhuman",
    "mimestream",
    "thunderbird",
    "teams",
    "microsoft teams",
})
BROWSER_APPS = frozenset({
    "safari",
    "com.apple.safari",
    "google chrome",
    "chrome",
    "com.google.chrome",
    "dia",
    "company.thebrowser.dia",
    "arc",
    "company.thebrowser.browser",
    "firefox",
    "org.mozilla.firefox",
    "brave browser",
    "brave",
    "com.brave.browser",
    "microsoft edge",
    "edge",
    "com.microsoft.edgemac",
    "opera",
    "vivaldi",
    "zen",
    "zen browser",
    "comet",
    "orion",
    "chromium",
})
SEARCH_BAR_LABEL = re.compile(
    r"\b(?:search|address(?:\s+and\s+search)?(?:\s+bar)?|url|location)\b",
    re.I,
)
CONFIRM_COMBOS = [
    {"cmd", "delete"},
    {"cmd", "shift", "delete"},
    {"cmd", "option", "delete"},
    {"cmd", "q"},
    {"cmd", "w"},
    {"cmd", "return"},
    {"cmd", "option", "escape"},
    {"cmd", "control", "q"},
]
SAFE_KEYS = {"up", "down", "left", "right", "tab", "escape", "pageup", "pagedown", "home", "end", "space"}
# Navigation, clipboard, view, styling and save combos that cannot send, delete or buy anything.
SAFE_COMBOS = [
    {"cmd", "l"}, {"cmd", "t"}, {"cmd", "f"}, {"cmd", "c"}, {"cmd", "a"}, {"cmd", "z"},
    {"cmd", "space"}, {"cmd", "tab"}, {"cmd", "shift", "t"}, {"cmd", "r"}, {"cmd", "["}, {"cmd", "]"},
    {"cmd", "="}, {"cmd", "-"}, {"shift", "tab"}, {"cmd", "shift", "tab"}, {"control", "tab"},
    *({"cmd", key} for key in "0123456789biukgsnphm,"),
    {"cmd", "shift", "n"}, {"cmd", "shift", "z"}, {"cmd", "shift", "/"}, {"cmd", "control", "f"},
    {"cmd", "left"}, {"cmd", "right"}, {"cmd", "up"}, {"option", "left"}, {"option", "right"},
    {"control", "left"}, {"control", "right"},
    {"shift", "up"}, {"shift", "down"}, {"shift", "left"}, {"shift", "right"},
]
HAS_NEWLINE = "type contains newline"
UNKNOWN_CLIPBOARD = "clipboard contents are unknown"
CHECK_VERBS = {"click", "double", "drag", "type", "press"}
DRAWING_KEYS = {"mouse", "shift", "option"}  # held while drawing
MAX_LABEL = 80  # characters of a control's name the decider reads


@dataclass
class Verdict:
    action: str  # allow | confirm | deny
    reason: str = ""
    risk: float | None = None  # normalized 0..1
    decision_ms: float | None = None
    backend: str = ""


def _norm_app(name: str | None) -> str:
    return (name or "").strip().lower().removesuffix(".app")


def _norm_keys(keys: list[str]) -> set[str]:
    return {k.removeprefix("right") if k.startswith("right") and k != "right" else k for k in keys}


def is_sensitive_app(name: str | None) -> bool:
    """Terminals and System Settings: text typed there can change the system."""
    return _norm_app(name) in SENSITIVE_TYPE_APPS


def is_chat_or_mail_app(name: str | None) -> bool:
    """Mail and chat apps where bare Return can send a message."""
    return _norm_app(name) in CHAT_OR_MAIL_APPS


def is_browser_app(name: str | None) -> bool:
    """Web browsers where URL / search bar navigation uses bare Return."""
    return _norm_app(name) in BROWSER_APPS


def is_field_click(cmd: Command) -> bool:
    """A click into a text field puts the cursor there, whatever the field is called."""
    return cmd.verb == "click" and cmd.role in TEXT_FIELD_ROLES and cmd.args.get("button", "left") == "left"


def is_field_dictation(cmd: Command) -> bool:
    """Text for a focused text field of a known app. Only dictation knows its
    focused role: a planner writes `type` without one."""
    return cmd.verb == "type" and cmd.role in TEXT_FIELD_ROLES and bool(cmd.app.strip())


def is_vague_label(label: str) -> bool:
    return bool(_VAGUE_LABEL_RE.match(label or ""))


def is_safe_combo(keys: set[str], app: str) -> bool:
    """Shortcuts that run without a question. Two of them depend on the app, so an
    unknown app asks: cmd+w ends what runs in a terminal, cmd+o in Finder opens any file."""
    if keys == {"cmd", "w"}:
        return bool(app.strip()) and not is_sensitive_app(app)
    if keys == {"cmd", "o"}:
        return bool(app.strip()) and _norm_app(app) not in FINDER
    return keys <= SAFE_KEYS or keys in SAFE_COMBOS


def describe_action(cmd: Command) -> str:
    """The command in the words a decider reads best: `click the "Bold" button in Notes`."""
    words = cmd.raw
    label = " ".join((cmd.target_label or cmd.said_label).split())[:MAX_LABEL]
    if label and cmd.verb in {"click", "double"}:
        role = re.sub(r"(?<=[a-z])(?=[A-Z])", " ", (cmd.role or "").removeprefix("AX")).lower()
        verb = "double-click" if cmd.verb == "double" else "click"
        words = f'{verb} the "{label}" {role}'.rstrip()
    return f"{words} in {cmd.app}" if cmd.app else words


def normalized_score(a: Answer, levels: int) -> float | None:
    if a.score is None:
        return None
    s = float(a.score)
    if levels > 1:
        s = s / (levels - 1)
    return max(0.0, min(1.0, s))


class SafetyGate:
    def __init__(
        self,
        decider: Decider | None = None,
        *,
        threshold: float = 0.6,
        timeout_s: float = 2.5,
        mode: str = "mutating",
        levels: int = len(q.RISK_CRITERIA),
        confirm: Callable[[Command, Verdict], Awaitable[bool]] | None = None,
        live: bool = False,
        focused_is_address_bar: bool = False,
    ):
        self.decider = decider
        self.fallback = LocalDecider()
        self.threshold = threshold
        self.timeout_s = timeout_s
        self.mode = mode
        self.levels = levels
        self.confirm = confirm
        self.live = live
        self.held: set[str] = set()
        self.focused_is_address_bar = focused_is_address_bar
        # 0 = idle, 1 = focused URL/search bar (cmd+l / browser search click),
        # 2 = typed single-line query into that bar -> next bare Return is navigation.
        self._nav_stage: int = 0
        # The user's own words for the running task; empty when another program wrote it.
        self.request = ""
        self.canvas_shown = False  # the app in front shows the tools of a drawing app
        self._typed = ""  # what the last command typed, or ""
        self._copied = False  # the clipboard holds a picture this task took

    def _is_safe_navigation_return(self, cmd: Command) -> bool:
        if is_sensitive_app(cmd.app) or is_chat_or_mail_app(cmd.app):
            return False
        if cmd.role == "AXSearchField":
            return True
        if cmd.navigation_return:
            return True
        if self._nav_stage >= 2:
            return True
        if self.focused_is_address_bar:
            return True
        return False

    def _asked_for_return(self, cmd: Command, app: str) -> bool:
        typed = self._typed if cmd.typed_before is None else cmd.typed_before
        if not self.request or is_sensitive_app(app):
            return False
        if spoken_return(self.request, app):
            return True
        if is_chat_or_mail_app(app):
            return False
        return asked_for_return(self.request, typed, app)

    def _record_nav_state(self, cmd: Command) -> None:
        if cmd.verb == "wait":
            return
        keys = _norm_keys(cmd.args["keys"]) if cmd.verb == "press" else set()
        # cmd+c with nothing selected keeps what was there, maybe a password: only our own picture counts.
        self._copied = cmd.verb == "copy_region" or self._copied and not (keys & {"cmd", "control"} and keys & {"c", "x"})
        typed, self._typed = self._typed, cmd.args.get("text", "") if cmd.verb == "type" else ""
        if cmd.verb == "press":
            if keys <= {"up", "down"}:
                self._typed = typed  # picking a suggestion for the typed words
            if keys == {"cmd", "l"}:
                self._nav_stage = 0 if (is_sensitive_app(cmd.app) or is_chat_or_mail_app(cmd.app)) else 1
                return
            if keys in ({"cmd", "t"}, {"cmd", "f"}) and is_browser_app(cmd.app):
                self._nav_stage = 1
                return
            if keys in ({"cmd", "a"}, {"delete"}, {"backspace"}) and self._nav_stage in (1, 2):
                return
            self._nav_stage = 0
            if keys == {"return"}:
                self.focused_is_address_bar = False
            return
        if cmd.verb == "type":
            text = cmd.args.get("text", "")
            single_line = "\n" not in text and "\r" not in text
            safe_app = not (is_sensitive_app(cmd.app) or is_chat_or_mail_app(cmd.app))
            if single_line and safe_app and (
                self._nav_stage == 1
                or self.focused_is_address_bar
                or cmd.role == "AXSearchField"
                or (is_browser_app(cmd.app) and cmd.role in {"AXComboBox", "AXTextField"} and SEARCH_BAR_LABEL.search(cmd.target_label or ""))
            ):
                self._nav_stage = 2
            else:
                self._nav_stage = 0
            return
        if cmd.verb in {"click", "double"}:
            if is_browser_app(cmd.app) and (
                cmd.role in {"AXSearchField", "AXComboBox"}
                or (cmd.target_label and SEARCH_BAR_LABEL.search(cmd.target_label))
            ):
                self._nav_stage = 1
            else:
                self._nav_stage = 0
                self.focused_is_address_bar = False
            return
        self._nav_stage = 0
        if cmd.verb in {"open_app", "open_url", "open_beside"}:
            self.focused_is_address_bar = False

    def rule_check(self, cmd: Command) -> Verdict | None:
        raw = cmd.raw or ""
        label = cmd.target_label or ""
        if cmd.verb == "highlight":  # draws over words that are already on the page
            return None
        if DENY_TEXT.search(raw) or (label and DENY_TEXT.search(label)):
            return Verdict("deny", "dangerous shell text")
        if cmd.verb in {"open_url", "open_beside"}:
            url = cmd.args.get("url", "")
            if not isinstance(url, str) or validate_url(url) is None:
                return Verdict("deny", "unsafe or invalid URL")
            app = cmd.args.get("app")
            if app is not None and (not isinstance(app, str) or validate_app_name(app) is None):
                return Verdict("deny", "invalid app name")
            return None
        if cmd.verb == "type":
            text = cmd.args.get("text", "")
            if DENY_TEXT.search(text):
                return Verdict("deny", "dangerous shell text")
            if "\n" in text or "\r" in text:
                return Verdict("confirm", HAS_NEWLINE)
            if is_sensitive_app(cmd.app):
                return Verdict("confirm", f"typing into sensitive app {cmd.app!r}")
        if cmd.verb == "drag" and self._asked_for_drag(cmd):
            return None
        if self.is_stroke(cmd):
            return None
        if cmd.verb == "drag" or (cmd.verb == "hold" and cmd.args["key"] != "mouse"):
            return Verdict("confirm", "persistent input or drag")
        if cmd.verb in {"click", "double", "press"}:
            if label and not is_field_click(cmd) and is_risky_label(label, cmd.role):
                return Verdict("confirm", f"risky target label {label!r}")
            # The planner's own name counts unless the app names a control that can be pressed
            # itself: an unnamed Send button sits inside a named text box, row or cell.
            if cmd.said_label and (not label or cmd.role not in PRESSABLE_ROLES) and is_risky_label(cmd.said_label):
                return Verdict("confirm", f"risky target {cmd.said_label!r}")
            if cmd.verb in {"click", "double"} and is_risky_label(raw, cmd.role):
                return Verdict("confirm", f"risky target in {raw!r}")
        if cmd.verb == "press":
            keys = _norm_keys(cmd.args["keys"])
            if {"cmd", "v"} <= keys or {"control", "v"} <= keys:
                return Verdict("confirm", UNKNOWN_CLIPBOARD)
            if any(c <= keys for c in CONFIRM_COMBOS) and not is_safe_combo(keys, cmd.app):
                return Verdict("confirm", f"irreversible key combo {'+'.join(cmd.args['keys'])}")
            if keys == {"return"} and not self._is_safe_navigation_return(cmd):
                cmd.requested_return = self._asked_for_return(cmd, cmd.app)
                if not cmd.requested_return:
                    return Verdict("confirm", BARE_RETURN)
        return None

    def needs_risk_check(self, cmd: Command) -> bool:
        if self.is_stroke(cmd):
            return False
        if self.mode != "off" and cmd.verb == "hold" and cmd.args.get("key") == "mouse":
            return True  # a button press, same risk as a click
        if self.mode == "off" or cmd.verb not in CHECK_VERBS:
            return False
        if cmd.verb == "press":
            keys = _norm_keys(cmd.args["keys"])
            if keys == {"return"} and (cmd.requested_return or self._is_safe_navigation_return(cmd)):
                return False
            return not is_safe_combo(keys, cmd.app)
        if cmd.verb in {"click", "double"} and is_harmless_label(cmd.target_label or "", cmd.role):
            return False
        if is_field_click(cmd) or cmd.verb == "drag" and self._asked_for_drag(cmd):
            return False
        if cmd.verb == "type":
            # rule_check has already stopped shell text, newlines and sensitive apps. What is
            # left submits nothing: Return and the buttons are checked on their own. One
            # character can be a shortcut, and an unknown app can be a terminal.
            text = cmd.args.get("text", "")
            if not cmd.role and cmd.app.strip() and len(text.strip()) > 1 or self.request and was_said(text, self.request):
                return False
        return not is_field_dictation(cmd)

    def drawing(self, app: str) -> bool:
        """The user asked for a drawing, or a drawing app is in front."""
        app = _norm_app(app)
        if not app or app in FINDER or is_sensitive_app(app) or is_chat_or_mail_app(app):
            return False
        return self.canvas_shown or asked_to_draw(self.request)

    def is_stroke(self, cmd: Command, app: str | None = None) -> bool:
        """One step of a drawing: a tool key, a drag, the mouse held down, a click on the canvas.
        Each can be undone and none leaves the canvas, so none is worth a question. A control
        with a name ("Share", "Reset the canvas") and any shortcut with cmd are still judged."""
        if cmd.verb not in {"drag", "hold", "move", "scroll", "click", "double", "type", "press"}:
            return False
        if not self.drawing(cmd.app if app is None else app):
            return False
        if cmd.verb == "hold":
            return cmd.args["key"] in DRAWING_KEYS
        if cmd.verb in {"click", "double"}:
            return not cmd.target_label and not is_risky_label(cmd.said_label) and asked_to_draw(self.request)
        if cmd.verb == "press":
            plain = _norm_keys(cmd.args["keys"]) - {"shift", "option"}
            return len(plain) == 1 and all(len(k) == 1 or k in {"delete", "backspace"} for k in plain)
        return True

    def _asked_for_drag(self, cmd: Command, app: str | None = None) -> bool:
        """"highlight this" needs a drag. In Finder a drag moves files."""
        app = _norm_app(cmd.app if app is None else app)
        return bool(app and app not in FINDER and not is_sensitive_app(app) and DRAG_RE.search(self.request))

    def _limit(self, cmd: Command, context: str) -> float:
        """The score that asks. Without a name the model sees only the request."""
        if is_sensitive_app(cmd.app):
            return self.threshold
        if self._named(cmd):
            return round(min(self.threshold + NAMED_MARGIN, 1.0), 2)
        task = context.partition("\nRecent:")[0]
        if cmd.verb == "click" and not (cmd.target_label or cmd.said_label) and not (ACTS_RE.search(task) or COMMITS_RE.search(task)):
            return max(self.threshold, NAMELESS_LIMIT)
        return self.threshold

    def _named(self, cmd: Command) -> bool:
        """A click whose control has a telling name. It is judged by that name alone:
        with "send" in the request the model calls every control risky."""
        return cmd.verb in {"click", "double"} and not _VAGUE_LABEL_RE.match(cmd.target_label or cmd.said_label)

    async def risk(self, cmd: Command, frame: Frame | None, context: str) -> tuple[float | None, float, str]:
        question = q.risk(self.levels)
        text = f"Proposed action: {describe_action(cmd)}\n{context}".strip()
        images = [frame] if frame is not None else []
        t0 = time.perf_counter()
        answers = None
        backend = ""
        if self.decider is not None:
            try:
                answers = await asyncio.wait_for(
                    self.decider.decide([question], text=text, images=images), timeout=self.timeout_s
                )
                backend = getattr(self.decider, "name", "decider")
            except Exception as exc:
                backend = f"local (decider failed: {type(exc).__name__})"
        if answers is None:
            answers = await self.fallback.decide([question], text=text)
            backend = backend or "local"
        ms = (time.perf_counter() - t0) * 1000
        return normalized_score(answers[0], self.levels), ms, backend

    async def assess(self, cmd: Command, frame: Frame | None = None, context: str = "") -> Verdict:
        """Rules + risk score, no user interaction. Safe to run concurrently for
        several streamed commands so risk latency overlaps model writing.

        Hard invariant: a decider may ONLY escalate (allow -> confirm),
        NEVER downgrade a rule verdict (confirm/deny stays confirm/deny).
        """
        v = self.rule_check(cmd)
        if v is not None and v.action in {"deny", "confirm"}:
            return v
        if self.needs_risk_check(cmd):
            named = self._named(cmd)
            score, ms, backend = await self.risk(cmd, frame, "" if named or cmd.verb == "type" else context)
            limit = self._limit(cmd, context)
            if score is not None and score >= limit:
                return Verdict("confirm", f"risk {score:.2f} >= {limit}", score, ms, backend)
            return Verdict("allow", "", score, ms, backend)
        return v or Verdict("allow")

    async def check(self, cmd: Command, frame: Frame | None = None, context: str = "") -> Verdict:
        return await self.finalize(cmd, await self.assess(cmd, frame, context))

    def ordered_verdict(self, cmd: Command, v: Verdict) -> Verdict:
        # Assessments run concurrently. Only here do we know what ran before this line.
        if v.reason == UNKNOWN_CLIPBOARD and self._copied and cmd.app.strip() and not is_sensitive_app(cmd.app) and not self.held:
            return Verdict("allow")  # the picture this task took
        if self.held <= DRAWING_KEYS and (self.is_stroke(cmd) or self.held and self.drawing(cmd.app)):
            return v
        if v.action == "allow" and (cmd.verb == "hold" or (
            self.held and cmd.verb in CHECK_VERBS | {"move", "scroll"}
        )):
            return Verdict("confirm", "held input: " + ", ".join(sorted(self.held)) if self.held else "hold mouse")
        return v

    async def finalize(self, cmd: Command, v: Verdict) -> Verdict:
        """Ask the user for confirmation in command order."""
        v = self.ordered_verdict(cmd, v)
        # A dialog may have opened under a click: only on a canvas does it land on a changed screen.
        cmd.stroke = v.action == "allow" and self.is_stroke(cmd) and (cmd.verb not in {"click", "double"} or self.canvas_shown)
        if v.action == "confirm" and self.live:
            ok = False
            if self.confirm is not None:
                try:
                    ok = await self.confirm(cmd, v)
                except Exception:
                    ok = False
            if ok:
                v.action, v.reason = "allow", v.reason + " (confirmed by user)"
            else:
                v.action, v.reason = "deny", v.reason + " (not confirmed)"
        if v.action != "deny":
            if cmd.verb == "hold":
                self.held.add(cmd.args["key"])
            elif cmd.verb == "release":
                if cmd.args["key"] == "all":
                    self.held.clear()
                else:
                    self.held.discard(cmd.args["key"])
            self._record_nav_state(cmd)
        return v


async def terminal_confirm(cmd: Command, verdict: Verdict) -> bool:
    prompt = f"\n[confirm] {cmd.raw}  ({verdict.reason}). Run it? [y/N] "
    try:
        answer = await asyncio.wait_for(asyncio.to_thread(input, prompt), timeout=60)
    except Exception:
        return False
    return answer.strip().lower() in {"y", "yes"}
