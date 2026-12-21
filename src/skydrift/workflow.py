"""Compose existing native shortcuts into a bounded, local workflow."""

import random
import re
from string import ascii_uppercase
from urllib.parse import urlsplit

import httpx

from .commands import Command, parse_line
from .fastpath import FastPath
from .providers._http import client, is_loopback

WORKFLOW_PROMPT = """Choose the next command ID only. Do the earliest unfinished part of the user's task, using State and Confirmed. A command that was confirmed should not be repeated. Choose done only after all parts have happened. If a step is ambiguous use say. If asked only to mark, use circle. Output a single letter from Options."""
WORKFLOW_VERBS = {"press", "open_app", "click", "circle", "scroll", "type", "say", "done"}
_SEPARATOR = re.compile(r'"(?:\\.|[^"\\])*"|[,;]?\s+(?:and\s+)?then\s+', re.I)
_DONE = 'done "The workflow is complete."'
_DEFER = 'say "What should I do next?"'

_SAFE_KEYS = {("cmd", key) for key in ("a", "b", "c", "f", "g", "i", "l", "n", "o", "s", "t", "v", "z")}


def workflow_endpoint(url: str) -> str:
    try:
        parts = urlsplit(url)
        if (
            parts.scheme == "http" and parts.port
            and parts.username is None and parts.password is None
            and not parts.query and not parts.fragment and parts.path in {"", "/"}
            and is_loopback(url)
        ):
            return url.rstrip("/")
    except (ValueError, TypeError):
        pass
    return ""


def workflow_messages(request: str, state: str, confirmed: list[str], choices: list[str]) -> list[dict]:
    options = "\n".join(f"{key}: {action}" for key, action in zip(ascii_uppercase, choices))
    return [
        {"role": "system", "content": WORKFLOW_PROMPT},
        {"role": "user", "content": (
            f"Task: {request}\nState: {state}\nConfirmed: "
            + ("; ".join(confirmed) if confirmed else "none") + f"\nOptions:\n{options}"
        )},
    ]


def compile_workflow(request: str, app: str) -> list[Command]:
    """Only accept all-known steps. Leave other requests to the existing route."""
    clauses = []
    start = 0
    for separator in _SEPARATOR.finditer(request):
        if separator[0].startswith('"'):
            continue
        clauses.append(request[start:separator.start()].strip())
        start = separator.end()
    clauses.append(request[start:].strip())
    if not 2 <= len(clauses) <= 4 or not all(clauses):
        return []

    fast = FastPath()
    commands = []
    for clause in clauses:
        if len(clause) > 250 or "\n" in clause or "\r" in clause:
            return []
        literal = parse_line(clause)
        if isinstance(literal, Command) and (
            literal.verb == "type" and re.fullmatch(r'type\s+"(?:\\.|[^"\\])*"', clause, re.I)
            or literal.verb == "press" and tuple(literal.args["keys"]) in _SAFE_KEYS
        ):
            command = literal
            command.app = app
        else:
            result = fast.match(clause, app=app)
            if result is None or result.kind != "command" or len(result.commands or []) != 1:
                return []
            command = result.commands[0]
            if command.verb not in {"open_app", "press"} or result.meta.get("rule") not in {"open_app", "shortcut"}:
                return []
            if command.verb == "press" and command.args["keys"] == ["return"]:
                return []
        commands.append(command)
        if command.verb == "open_app":
            app = command.args["app"]
    if len({cmd.raw for cmd in commands}) != len(commands):
        return []  # a repeated command cannot be disambiguated by the selection contract
    return commands


def workflow_choices(request: str, commands: list[Command], turn: int) -> list[str]:
    choices = [cmd.raw for cmd in commands] + [_DONE, _DEFER, "press escape", "press cmd+l"]
    choices = list(dict.fromkeys(choices))
    random.Random(f"{request}/{turn}").shuffle(choices)
    return choices


class WorkflowSelectorOffline(Exception):
    """Pilot could not be reached before it returned a proposal."""


async def select_workflow_command(
    url: str, request: str, state: str, confirmed: list[str], choices: list[str],
) -> str | None:
    """Accept a single option ID. Ignore anything else returned by the model."""
    try:
        r = await client(url).post(
            f"{url}/v1/next-action",
            json={"request": request, "state": state, "confirmed": confirmed, "choices": choices},
            timeout=1.5,
        )
        r.raise_for_status()
        choice = r.json().get("choice")
    except (httpx.ConnectError, httpx.ConnectTimeout) as exc:
        raise WorkflowSelectorOffline from exc
    except (httpx.HTTPError, ValueError, AttributeError):
        return None
    return dict(zip(ascii_uppercase, choices)).get(choice) if isinstance(choice, str) else None
