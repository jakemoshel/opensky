"""ChatGPT Plus through the official Codex CLI (`codex app-server --stdio`).

Codex is used as a plain text streamer: one ephemeral thread per planner turn,
deltas from `item/agentMessage/delta`, no tools. One warm process is shared by
every provider instance with the same CODEX_HOME.

Sign-in lives in Skydrift's own CODEX_HOME (default
~/.skydrift/codex-home). The user's ~/.codex is never read or copied:
refreshing a copied token would sign them out of their main Codex.
"""
from __future__ import annotations

import asyncio
import base64
import json
import logging
import os
import re
import shutil
import time
import webbrowser
from collections import deque
from datetime import datetime
from io import BytesIO
from pathlib import Path
from typing import Any, AsyncIterator, Callable, Coroutine, Sequence

from PIL import Image

from ..commands import PIXELS
from ..config import DEFAULT_MODELS
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec

log = logging.getLogger(__name__)

AUTH_ORIGIN = "https://auth.openai.com/"
MAX_EDGE = 1024
JPEG_QUALITY = 65
REQUEST_TIMEOUT_S = 30.0
TURN_IDLE_TIMEOUT_S = 90.0  # no event for this long: give up on the turn
LOGIN_TIMEOUT_S = 300.0
LINE_LIMIT = 64 * 1024 * 1024  # Codex echoes each screenshot back on one line
MAX_WARM_THREADS = 4

MISSING_CLI = (
    "Codex CLI not found. Install with 'npm i -g @openai/codex' or choose another provider in Settings."
)
SIGNED_OUT = "Not signed in to ChatGPT. Sign in with ChatGPT in Settings."
TOOL_BLOCKED = "Unexpected tool invocation blocked"
FAST_TIER = "priority"  # what Codex calls its Fast mode on the wire

# A Mac app launched from Finder has a minimal PATH, so look where npm and
# Homebrew put `codex` (and the `node` it needs) as well.
EXTRA_PATHS = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "~/.npm-global/bin",
    "~/.local/bin",
    "~/.volta/bin",
    "~/.bun/bin",
)

# Every key was checked with `codex app-server --stdio` (0.178.0).
# skills.include_instructions: without it ~/.agents/skills enters the prompt
# even with an isolated CODEX_HOME. agents.enabled: about 10 KB per request.
LOCKDOWN = (
    'model_provider="openai"',
    'web_search="disabled"',
    "features.shell_tool=false",
    "features.apps=false",
    "features.hooks=false",
    "features.plugins=false",
    "features.computer_use=false",
    "features.browser_use=false",
    "features.memories=false",
    "features.image_generation=false",
    "skills.include_instructions=false",
    "agents.enabled=false",
    "features.view_image=false",
    "features.goals=false",
    "features.sleep_tool=false",
    "features.tool_suggest=false",
    "features.multi_agent=false",
    "features.skill_mcp_dependency_install=false",
    "features.in_app_browser=false",
    "features.browser_use_external=false",
    "features.shell_snapshot=false",
    "features.model_catalog_in_context=false",
    "features.daemon_auto_start=false",
    "features.deferred_tool_world_state=false",
    "skills.bundled.enabled=false",
    "include_permissions_instructions=false",
    "include_environment_context=false",
)

_UNKNOWN_CONFIG_RE = re.compile(r"unknown configuration field [`'\"]([^`'\"]+)[`'\"]", re.I)
_UNSUPPORTED_LOCKDOWN_KEYS: set[str] = set()
_MAX_LOCKDOWN_RETRIES = 8

# Anything else is a tool. Codex still offers the model an `exec` tool that no
# flag removes, so a turn that starts one is interrupted.
TEXT_ITEMS = {"agentMessage", "userMessage", "reasoning"}

_LIMIT_INFO = {"usageLimitExceeded", "rateLimitExceeded"}
_LIMIT_TEXT = re.compile(r"usage limit|rate.?limit|quota|\b429\b", re.I)


# ------------------------------------------------------------------ launching
def codex_home(config: Any = None) -> Path:
    raw = os.environ.get("SKYDRIFT_CODEX_HOME") or getattr(config, "codex_home", "") or "~/.skydrift/codex-home"
    home = Path(raw).expanduser().resolve()
    if home == (Path.home() / ".codex").resolve():
        raise ProviderError("OpenSkyDiver needs its own Codex home. Do not point it at ~/.codex.")
    return home


def has_chatgpt_auth(config: Any = None) -> bool:
    """True when Skydrift's isolated CODEX_HOME has a saved auth.json (no subprocess)."""
    try:
        home = codex_home(config)
    except ProviderError:
        return False
    return (home / "auth.json").is_file()


def _search_path() -> str:
    dirs = [d for d in os.environ.get("PATH", "").split(os.pathsep) if d]
    extra = [str(Path(d).expanduser()) for d in EXTRA_PATHS]
    return os.pathsep.join([*dirs, *(d for d in extra if d not in dirs)])


def codex_binary() -> str:
    path = shutil.which("codex", path=_search_path())
    if path is None:
        raise ProviderError(MISSING_CLI)
    return path


def child_env(home: Path) -> dict[str, str]:
    """The whole environment Codex gets. An allowlist, so no API key can leak in."""
    env = {
        "PATH": _search_path(),
        "HOME": str(Path.home()),
        "CODEX_HOME": str(home),
        "LANG": os.environ.get("LANG") or "en_US.UTF-8",
    }
    if os.environ.get("TMPDIR"):
        env["TMPDIR"] = os.environ["TMPDIR"]
    return env


def _private_dir(path: Path) -> Path:
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.chmod(0o700)
    return path


# --------------------------------------------------------------------- errors
class RpcError(ProviderError):
    """Codex answered a request with an error object."""

    def __init__(self, error: Any):
        self.error = error if isinstance(error, dict) else {"message": str(error)}
        super().__init__(f"Codex error: {str(self.error.get('message') or 'unknown')[:200]}")


def _reset_time(limits: dict | None) -> str | None:
    """Local time when the exhausted window (else the fullest one) resets."""
    windows = [w for w in ((limits or {}).get("primary"), (limits or {}).get("secondary")) if w and w.get("resetsAt")]
    if not windows:
        return None
    full = [w for w in windows if (w.get("usedPercent") or 0) >= 100]
    # With both windows exhausted, usage returns only when the later one resets.
    at = max(w["resetsAt"] for w in full) if full else max(windows, key=lambda w: w.get("usedPercent") or 0)["resetsAt"]
    when = datetime.fromtimestamp(at)
    clock = when.strftime("%I:%M %p").lstrip("0")
    return clock if when.date() == datetime.now().date() else f"{when.strftime('%b')} {when.day}, {clock}"


def limit_message(limits: dict | None) -> str:
    reset = _reset_time(limits)
    return (
        "ChatGPT Plus limit reached"
        + (f" — resets at {reset}" if reset else "")
        + ". Switch to Ollama or an API key in Settings."
    )


def _is_limit(error: dict) -> bool:
    info = error.get("codexErrorInfo")
    if isinstance(info, dict):
        return any(isinstance(v, dict) and v.get("httpStatusCode") == 429 for v in info.values())
    if info in _LIMIT_INFO:
        return True
    return info in (None, "other") and bool(_LIMIT_TEXT.search(str(error.get("message") or "")))


# ------------------------------------------------------------------ background
_background: set[asyncio.Task] = set()


def _spawn(coro: Coroutine[Any, Any, Any]) -> None:
    """Run best-effort work. A real failure shows up again on the next turn."""

    async def run() -> None:
        try:
            await coro
        except ProviderError:
            pass

    task = asyncio.get_running_loop().create_task(run())
    _background.add(task)
    task.add_done_callback(_background.discard)


# ------------------------------------------------------------------ app server
class AppServer:
    """One `codex app-server` process: JSON lines on stdin and stdout."""

    def __init__(self, proc: asyncio.subprocess.Process, workspace: Path):
        self.proc = proc
        self.workspace = workspace
        self.closed = False
        self.account: dict | None = None
        self.limits: dict | None = None
        self._seq = 0
        self._calls: dict[int, asyncio.Future] = {}
        self._queues: dict[str, asyncio.Queue] = {}  # thread id or "login" -> events
        self._warm: dict[tuple[str, str], asyncio.Task] = {}  # (model, instructions) -> fresh thread id
        self._stderr_lines: deque[str] = deque(maxlen=20)
        self._reader = asyncio.create_task(self._read())
        self._stderr_reader = asyncio.create_task(self._read_stderr())

    @classmethod
    async def start(cls, config: Any) -> "AppServer":
        binary = codex_binary()
        home = codex_home(config)
        try:
            _private_dir(home)
            workspace = _private_dir(home / "workspace")  # stays empty
        except OSError as exc:
            raise ProviderError(f"Could not start Codex: {exc.strerror or type(exc).__name__}") from exc

        for _ in range(_MAX_LOCKDOWN_RETRIES + 1):
            flags = [f for f in LOCKDOWN if f.split("=", 1)[0].strip() not in _UNSUPPORTED_LOCKDOWN_KEYS]
            try:
                proc = await asyncio.create_subprocess_exec(
                    binary, "app-server", "--stdio", *(arg for flag in flags for arg in ("-c", flag)),
                    stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                    env=child_env(home),
                    cwd=workspace,
                    limit=LINE_LIMIT,
                )
            except OSError as exc:
                raise ProviderError(f"Could not start Codex: {exc.strerror or type(exc).__name__}") from exc
            server = cls(proc, workspace)
            try:
                await server.request("initialize", {
                    "clientInfo": {"name": "skydrift", "title": "OpenSkyDiver", "version": "0.2.0"},
                    "capabilities": {"experimentalApi": True},
                })
                server.send({"method": "initialized", "params": {}})
                await server.read_account()
            except BaseException:
                # Drain any immediate stderr before killing so we can detect removed -c keys.
                try:
                    await asyncio.wait_for(asyncio.shield(server._stderr_reader), timeout=0.25)
                except (TimeoutError, asyncio.CancelledError):
                    pass
                stderr_text = "\n".join(server._stderr_lines)
                await server.aclose()
                unknown = [m.group(1).strip() for m in _UNKNOWN_CONFIG_RE.finditer(stderr_text)]
                newly_dropped = [k for k in unknown if k and k not in _UNSUPPORTED_LOCKDOWN_KEYS]
                if newly_dropped:
                    _UNSUPPORTED_LOCKDOWN_KEYS.update(newly_dropped)
                    log.warning("Codex CLI rejected unknown config keys %s; retrying without them", newly_dropped)
                    continue
                if stderr_text:
                    log.warning("Codex app-server failed to start: %s", stderr_text)
                raise
            if server.signed_in:
                _spawn(server.read_limits())
            return server
        raise ProviderError("Codex stopped unexpectedly. Try again.")

    # -------------------------------------------------------------- transport
    def send(self, message: dict) -> None:
        if self.closed or self.proc.stdin is None or self.proc.stdin.is_closing():
            raise ProviderError("Codex stopped unexpectedly. Try again.")
        self.proc.stdin.write(json.dumps(message).encode() + b"\n")

    def call(self, method: str, params: dict) -> asyncio.Future:
        self._seq += 1
        future = asyncio.get_running_loop().create_future()
        future.add_done_callback(lambda f: f.cancelled() or f.exception())  # fire-and-forget calls stay quiet
        self.send({"id": self._seq, "method": method, "params": params})
        self._calls[self._seq] = future
        return future

    async def request(self, method: str, params: dict, timeout: float = REQUEST_TIMEOUT_S) -> dict:
        return await self.reply(self.call(method, params), method, timeout)

    @staticmethod
    async def reply(future: asyncio.Future, method: str, timeout: float = REQUEST_TIMEOUT_S) -> dict:
        try:
            return await asyncio.wait_for(asyncio.shield(future), timeout)
        except TimeoutError as exc:
            raise ProviderError(f"Codex did not answer {method} within {timeout:.0f} s") from exc

    async def _read_stderr(self) -> None:
        if self.proc.stderr is None:
            return
        try:
            while line := await self.proc.stderr.readline():
                text = line.decode("utf-8", errors="replace").strip()
                if text:
                    self._stderr_lines.append(text[:400])
        except (ValueError, OSError):
            pass

    async def _read(self) -> None:
        assert self.proc.stdout is not None
        try:
            while line := await self.proc.stdout.readline():
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if isinstance(message, dict):
                    self._route(message)
        except (ValueError, OSError, ProviderError):
            pass  # an oversized line or a broken pipe: the process is unusable
        finally:
            self.kill()

    def _route(self, message: dict) -> None:
        method, params = message.get("method"), message.get("params") or {}
        if method is None:
            future = self._calls.pop(message.get("id"), None)
            if future is not None and not future.done():
                if "error" in message:
                    future.set_exception(RpcError(message["error"]))
                else:
                    future.set_result(message.get("result") or {})
            return
        if "id" in message:  # Codex asks us for something (an approval, a tool): never granted
            self.send({"id": message["id"], "error": {"code": -32601, "message": "Unsupported request"}})
            return
        if method == "account/rateLimits/updated":
            self._merge_limits(params.get("rateLimits"))
            return
        queue = self._queues.get("login" if method == "account/login/completed" else params.get("threadId"))
        if queue is not None:
            queue.put_nowait((method, params))

    def subscribe(self, key: str) -> asyncio.Queue:
        self._queues[key] = queue = asyncio.Queue()
        return queue

    def unsubscribe(self, key: str, queue: asyncio.Queue) -> None:
        if self._queues.get(key) is queue:
            del self._queues[key]

    def kill(self) -> None:
        """Stop the process and fail everything that still waits on it."""
        if self.closed:
            return
        self.closed = True
        if self.proc.returncode is None:
            try:
                self.proc.kill()
            except ProcessLookupError:
                pass
        error = ProviderError("Codex stopped unexpectedly. Try again.")
        for future in self._calls.values():
            if not future.done():
                future.set_exception(error)
        self._calls.clear()
        for queue in self._queues.values():
            queue.put_nowait(error)

    async def aclose(self) -> None:
        self.kill()
        self._reader.cancel()
        self._stderr_reader.cancel()
        await asyncio.gather(self._reader, self._stderr_reader, return_exceptions=True)
        await self.proc.wait()

    # ---------------------------------------------------------------- account
    @property
    def signed_in(self) -> bool:
        return (self.account or {}).get("type") == "chatgpt"

    async def read_account(self) -> None:
        self.account = (await self.request("account/read", {"refreshToken": False})).get("account")

    async def read_limits(self) -> None:
        result = await self.request("account/rateLimits/read", {})
        # The reply also carries an account id: keep only the usage fields.
        self.limits = {**(result.get("rateLimits") or {}), "ordinaryUsageAllowed": result.get("ordinaryUsageAllowed")}

    def _merge_limits(self, update: dict | None) -> None:
        known = self.limits or {}
        if not update or known.get("limitId") not in (None, update.get("limitId")):
            return
        self.limits = {**known, **{k: v for k, v in update.items() if v is not None}}

    async def require_usable(self) -> None:
        if not self.signed_in:
            await self.read_account()
        if not self.signed_in:
            raise ProviderError(SIGNED_OUT)
        if (self.limits or {}).get("ordinaryUsageAllowed") is False:
            await self.read_limits()  # it may have reset since
            if self.limits["ordinaryUsageAllowed"] is False:
                raise ProviderError(limit_message(self.limits))

    async def explain(self, error: dict) -> ProviderError:
        """The user-facing version of a failed turn."""
        if _is_limit(error):
            try:
                await asyncio.wait_for(self.read_limits(), 3.0)  # for the reset time
            except (ProviderError, TimeoutError):
                pass
            return ProviderError(limit_message(self.limits))
        if error.get("codexErrorInfo") == "unauthorized":
            return ProviderError("ChatGPT sign-in expired. Sign in with ChatGPT again in Settings.")
        return RpcError(error)

    # ---------------------------------------------------------------- threads
    async def _start_thread(self, model: str, instructions: str) -> str:
        result = await self.request("thread/start", {
            "model": model,
            "modelProvider": "openai",
            "ephemeral": True,
            "cwd": str(self.workspace),
            "sandbox": "read-only",
            "approvalPolicy": "never",
            "environments": [],
            "baseInstructions": instructions,
        })
        return result["thread"]["id"]

    def warm_thread(self, model: str, instructions: str) -> None:
        """Start the next turn's empty thread now. Screenshots never pile up in context."""
        key = (model, instructions)
        if self.closed or key in self._warm:
            return
        while len(self._warm) >= MAX_WARM_THREADS:
            self._warm.pop(next(iter(self._warm))).cancel()
        task = asyncio.create_task(self._start_thread(model, instructions))
        task.add_done_callback(lambda t: t.cancelled() or t.exception())
        self._warm[key] = task

    async def take_thread(self, model: str, instructions: str) -> str:
        task = self._warm.pop((model, instructions), None)
        if task is not None:
            try:
                return await task
            except ProviderError:
                pass  # start a new one, which reports its own error
        return await self._start_thread(model, instructions)

    def drop_warm_threads(self) -> None:
        for task in self._warm.values():
            task.cancel()
        self._warm.clear()


# One process per CODEX_HOME, like the pooled HTTP clients in _http.
_servers: dict[Path, tuple[asyncio.AbstractEventLoop, asyncio.Task]] = {}


async def app_server(config: Any) -> AppServer:
    home, loop = codex_home(config), asyncio.get_running_loop()
    entry = _servers.get(home)
    if entry is not None:
        owner, task = entry
        usable = owner is loop and (
            not task.done() or not (task.cancelled() or task.exception() or task.result().closed)
        )
        if not usable:
            del _servers[home]
            entry = None
    if entry is None:
        task = loop.create_task(AppServer.start(config))
        task.add_done_callback(lambda t: t.cancelled() or t.exception())
        _servers[home] = (loop, task)
    return await asyncio.shield(task)


async def aclose_all() -> None:
    """Stop every Codex process started on this event loop."""
    loop = asyncio.get_running_loop()
    bg = [t for t in list(_background) if t.get_loop() is loop and not t.done()]
    for t in bg:
        t.cancel()
    if bg:
        await asyncio.gather(*bg, return_exceptions=True)
    for home, (owner, task) in list(_servers.items()):
        del _servers[home]
        if owner is loop:
            try:
                await (await task).aclose()
            except ProviderError:
                pass


# -------------------------------------------------------------------- provider
class _Turn:
    """Cancellation state of one `stream()` call."""

    def __init__(self) -> None:
        self.cancelled = False
        self.finished = False
        self._interrupt: Callable[[], None] | None = None
        self._events: asyncio.Queue | None = None

    def begin(self, server: AppServer, thread_id: str, started: asyncio.Future, events: asyncio.Queue) -> None:
        def send(reply: asyncio.Future) -> None:
            if reply.cancelled() or reply.exception():
                return  # the turn never started
            try:
                server.call("turn/interrupt", {"threadId": thread_id, "turnId": reply.result()["turn"]["id"]})
            except ProviderError:
                pass  # the process is gone, and the turn with it

        # The turn id is only known once Codex answers turn/start.
        self._interrupt = lambda: send(started) if started.done() else started.add_done_callback(send)
        self._events = events

    def interrupt(self) -> None:
        if not self.finished and self._interrupt is not None:
            self.finished = True
            self._interrupt()

    def cancel(self) -> None:
        self.cancelled = True
        self.interrupt()
        if self._events is not None:
            self._events.put_nowait(None)  # end the stream without waiting for Codex


def image_size(width: int, height: int) -> tuple[int, int]:
    """The size of the copy that the model gets: at most 1024 px."""
    k = min(1.0, MAX_EDGE / max(1, width, height))
    return max(1, round(width * k)), max(1, round(height * k))


def encode_frame(frame: Frame) -> str:
    """A data URI of the smaller copy."""
    if 0 < frame.width <= MAX_EDGE and 0 < frame.height <= MAX_EDGE:
        return frame.data_url()
    try:
        with Image.open(BytesIO(frame.jpeg)) as image:
            target = image_size(*image.size)
            if target == image.size and image.format == "JPEG":
                return frame.data_url()
            image.draft("RGB", target)
            small = image if image.mode == "RGB" else image.convert("RGB")
            if small.size != target:
                small = small.resize(target, Image.Resampling.BILINEAR, reducing_gap=2.0)
            out = BytesIO()
            small.save(out, "JPEG", quality=JPEG_QUALITY)
    except (OSError, ValueError):
        return frame.data_url()
    return "data:image/jpeg;base64," + base64.b64encode(out.getvalue()).decode("ascii")


def _instructions(system: str) -> str:
    return f"{system}\nYou have no tools. Never call a tool; reply with text only.".lstrip()


class CodexProvider:
    supports_images = True
    supports_audio_in = False
    # Asked for a 0-1000 grid, this model often wrote pixels of its copy anyway, and every stroke
    # landed elsewhere (4 of 5 tries on a drawing). Asked for those pixels, it hit in 38 of 38.
    coordinate_space = PIXELS
    image_size = staticmethod(image_size)

    def __init__(self, model: str = "", config: Any = None):
        self.model = model or DEFAULT_MODELS["codex"]
        self.name = f"codex:{self.model}"
        self.timing = StreamTiming()
        self._config = config
        self._turn: _Turn | None = None

    def prewarm(self, system: str) -> None:
        """Start Codex and the first thread in the background (about 1.7 s cold)."""

        async def warm() -> None:
            server = await app_server(self._config)
            if server.signed_in:
                server.warm_thread(self.model, _instructions(system))

        _spawn(warm())

    async def cancel(self) -> None:
        """Interrupt the active turn. `stream()` then ends without an error."""
        if self._turn is not None:
            self._turn.cancel()

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,  # Codex has no output cap
    ) -> AsyncIterator[str]:
        self.timing = timing = StreamTiming()
        self._turn = turn = _Turn()
        instructions = _instructions("\n\n".join(m.content for m in messages if m.role == "system"))
        text = "\n\n".join(m.content for m in messages if m.role != "system")

        server = await app_server(self._config)
        await server.require_usable()
        if len(images) > 1:
            urls = list(await asyncio.gather(*(asyncio.to_thread(encode_frame, frame) for frame in images)))
        elif images:
            urls = [await asyncio.to_thread(encode_frame, images[0])]
        else:
            urls = []
        thread_id = await server.take_thread(self.model, instructions)
        if turn.cancelled:
            return
        events = server.subscribe(thread_id)
        try:
            started = server.call("turn/start", {
                "threadId": thread_id,
                "input": [
                    *({"type": "image", "url": url} for url in urls),
                    {"type": "text", "text": text, "text_elements": []},
                ],
                "effort": "low",
                **({"serviceTierForTurn": FAST_TIER} if getattr(self._config, "codex_fast", True) else {}),
            })
            turn.begin(server, thread_id, started, events)
            try:
                turn_id = (await server.reply(started, "turn/start"))["turn"]["id"]
            except RpcError as exc:
                raise await server.explain(exc.error) from exc
            timing.mark_headers()
            async for delta in self._deltas(server, turn, turn_id, events, timing):
                timing.mark_token()
                yield delta
            timing.mark_done()
        finally:
            turn.interrupt()  # no-op once the turn has completed
            server.unsubscribe(thread_id, events)
            server.warm_thread(self.model, instructions)

    async def _deltas(
        self, server: AppServer, turn: _Turn, turn_id: str, events: asyncio.Queue, timing: StreamTiming
    ) -> AsyncIterator[str]:
        tail = ""
        while True:
            try:
                event = await asyncio.wait_for(events.get(), TURN_IDLE_TIMEOUT_S)
            except TimeoutError as exc:
                raise ProviderError(f"Codex sent nothing for {TURN_IDLE_TIMEOUT_S:.0f} s") from exc
            if event is None or turn.cancelled:
                return
            if isinstance(event, ProviderError):
                raise event
            method, params = event
            if (params.get("turnId") or (params.get("turn") or {}).get("id") or turn_id) != turn_id:
                continue
            if method == "item/agentMessage/delta":
                if delta := params.get("delta"):
                    tail = delta
                    yield delta
            elif method == "item/started":
                kind = (params.get("item") or {}).get("type")
                if kind not in TEXT_ITEMS:
                    turn.interrupt()
                    raise ProviderError(TOOL_BLOCKED)
                if kind == "agentMessage" and tail and not tail.endswith("\n"):
                    yield "\n"  # a second message must not continue the first one's last line
            elif method == "thread/tokenUsage/updated":
                last = (params.get("tokenUsage") or {}).get("last") or {}
                timing.input_tokens, timing.output_tokens = last.get("inputTokens"), last.get("outputTokens")
            elif method == "error" and not params.get("willRetry"):
                raise await server.explain(params.get("error") or {})
            elif method == "turn/completed":
                turn.finished = True
                result = params.get("turn") or {}
                if result.get("status") != "completed":
                    raise await server.explain(
                        result.get("error") or {"message": f"turn ended as {result.get('status')}"}
                    )
                return


def create(model: str, config: Any) -> CodexProvider:
    return CodexProvider(model, config)


# -------------------------------------------------------------------- sign-in
async def _models(server: AppServer) -> list[str]:
    """Visible models that accept screenshots, the default one first."""
    rows: list[dict] = []
    cursor = None
    while True:
        page = await server.request("model/list", {"cursor": cursor} if cursor else {})
        rows += page.get("data") or []
        cursor = page.get("nextCursor")
        if not cursor:
            break
    usable = [m for m in rows if not m.get("hidden") and "image" in (m.get("inputModalities") or ["image"])]
    return [m["model"] for m in sorted(usable, key=lambda m: not m.get("isDefault"))]


async def chatgpt_status(cfg: Any) -> dict:
    """Never raises, and never returns the account's email or ids."""
    status: dict[str, Any] = {
        "installed": False, "signed_in": False, "plan": None, "models": [], "rate_limits": None, "error": None,
    }
    try:
        codex_binary()
        status["installed"] = True
        server = await app_server(cfg)
        await server.read_account()
        status["signed_in"] = server.signed_in
        status["plan"] = server.account.get("planType") if server.signed_in else None
        status["models"] = await _models(server)
        if server.signed_in:
            await server.read_limits()
            status["rate_limits"] = server.limits
    except ProviderError as exc:
        status["error"] = str(exc)
    return status


async def chatgpt_login(cfg: Any, open_browser: bool = True) -> dict:
    """Sign in inside Skydrift's own CODEX_HOME and wait for the result."""
    outcome: dict[str, Any] = {"ok": False, "url": None, "signed_in": False, "plan": None, "error": None}
    try:
        server = await app_server(cfg)
        await _login(server, outcome, open_browser)
    except ProviderError as exc:
        outcome["error"] = str(exc)
    return outcome


async def _login(server: AppServer, outcome: dict, open_browser: bool) -> None:
    previous = server._queues.get("login")
    if previous is not None:
        previous.put_nowait(ProviderError("A newer ChatGPT sign-in replaced this one."))
    events = server.subscribe("login")
    login_id = None
    try:
        started = await server.request("account/login/start", {"type": "chatgpt"})
        login_id, url = started.get("loginId"), str(started.get("authUrl") or "")
        if not url.startswith(AUTH_ORIGIN):
            raise ProviderError("Codex returned an unexpected sign-in address, so it was not opened.")
        outcome["url"] = url
        if open_browser:
            if await asyncio.to_thread(webbrowser.open, url) is False:
                raise ProviderError("Could not open a browser for the ChatGPT sign-in.")
        deadline = time.monotonic() + LOGIN_TIMEOUT_S
        while True:
            try:
                event = await asyncio.wait_for(events.get(), max(0.0, deadline - time.monotonic()))
            except TimeoutError as exc:
                raise ProviderError("ChatGPT sign-in timed out. Try again.") from exc
            if isinstance(event, ProviderError):
                raise event
            result = event[1]
            if result.get("loginId") in (None, login_id):
                break
        login_id = None  # finished: nothing left to cancel
        if not result.get("success"):
            raise ProviderError(f"ChatGPT sign-in failed: {str(result.get('error') or 'unknown error')[:200]}")
        server.drop_warm_threads()
        server.limits = None
        await server.read_account()
        if not server.signed_in:
            raise ProviderError(SIGNED_OUT)
        outcome.update(ok=True, signed_in=True, plan=server.account.get("planType"))
    finally:
        server.unsubscribe("login", events)
        if login_id is not None and not server.closed:
            server.call("account/login/cancel", {"loginId": login_id})
