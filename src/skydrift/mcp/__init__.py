"""OpenSkyDiver MCP tools. The app is the only live input backend."""

import json
import os
import sys
from contextlib import suppress

from .. import __version__

_VALID_MODES = ("dry-run", "background", "drive")
_VALID_DECISION_KINDS = ("predicate", "choice", "score")
_SUPPORTED_PROTOCOL_VERSIONS = {"2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"}
_DEFAULT_PROTOCOL_VERSION = "2025-03-26"


def load_config(*args, **kwargs):
    from ..config import load_config as _load_config

    return _load_config(*args, **kwargs)


def socket_path(port):
    from pathlib import Path

    directory = Path.home() / ".skydrift"
    directory.mkdir(mode=0o700, exist_ok=True)
    info = directory.stat()
    if info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise PermissionError("~/.skydrift must be private (0700)")
    if info.st_mode & 0o077:  # `make decider` may have made it, with the usual 755
        directory.chmod(0o700)
    return directory / f"control-{port}.sock"


def active_socket_path():
    return socket_path(0).parent / "control-active.sock"


def control_sockets():
    """Brains that may have the app connected, likeliest first: the one started
    last, the default port, then the others, newest first."""
    from pathlib import Path

    paths = [active_socket_path(), socket_path(8765)]
    others = {}
    for path in Path(paths[0]).parent.glob("control-*.sock"):
        with suppress(OSError):  # its brain may quit right now
            others[path] = path.lstat().st_mtime
    return list(dict.fromkeys([*paths, *sorted(others, key=others.get, reverse=True)]))


def _parse_control_reply(line: bytes):
    if not line:  # never send it to another brain: it may have run already
        raise ValueError("OpenSkyDiver stopped before it answered")
    try:
        response = json.loads(line.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError("OpenSkyDiver returned an invalid response") from exc
    if not isinstance(response, dict):
        raise ValueError("OpenSkyDiver returned an invalid response")
    if "error" in response:
        raise ValueError(response["error"])
    if "value" in response:
        return True, response["value"]
    if response.get("offline") is True:
        return False, None
    raise ValueError("OpenSkyDiver returned an invalid response")


class Bridge:
    def __init__(self):
        self.local = None
        self._loop = None
        self._loop_thread = None
        self._local_lock = None

    async def close(self):
        if self.local:
            await self.local.close()
            self.local = None

    def _ensure_local_sync(self):
        import asyncio
        import threading

        if self._local_lock is None:
            self._local_lock = threading.Lock()
        with self._local_lock:
            if self._loop is None:
                loop = asyncio.new_event_loop()
                ready = threading.Event()

                def _run():
                    asyncio.set_event_loop(loop)
                    ready.set()
                    loop.run_forever()

                thread = threading.Thread(target=_run, name="skydrift-mcp-local", daemon=True)
                thread.start()
                ready.wait()
                self._loop = loop
                self._loop_thread = thread
            if not self.local:
                from ..server import Session

                async def _make():
                    return Session(load_config())

                self.local = asyncio.run_coroutine_threadsafe(_make(), self._loop).result()
            return self._loop, self.local

    def close_sync(self):
        if self._loop is None:
            return
        import asyncio

        lock = self._local_lock
        if lock is None:
            return
        with lock:
            loop = self._loop
            thread = self._loop_thread
            local = self.local
            self._loop = None
            self._loop_thread = None
            self.local = None
        if loop is not None:
            async def _shutdown_local():
                try:
                    if local is not None:
                        await local.close()
                finally:
                    current = asyncio.current_task()
                    pending = [t for t in asyncio.all_tasks() if t is not current and not t.done()]
                    for task in pending:
                        task.cancel()
                    if pending:
                        await asyncio.gather(*pending, return_exceptions=True)

            try:
                if loop.is_running():
                    asyncio.run_coroutine_threadsafe(_shutdown_local(), loop).result(timeout=5)
            finally:
                if loop.is_running():
                    loop.call_soon_threadsafe(loop.stop)
                if thread is not None:
                    thread.join(timeout=5)
                loop.close()

    async def call(self, op, **args):
        import asyncio

        port_env = os.getenv("SKYDRIFT_PORT")
        for path in [socket_path(int(port_env))] if port_env else control_sockets():
            try:
                reader, writer = await asyncio.open_unix_connection(path, limit=16 << 20)
            except (FileNotFoundError, ConnectionRefusedError, OSError):
                continue
            try:
                writer.write(json.dumps(dict(op=op, **args)).encode() + b"\n")
                await writer.drain()
                line = await reader.readline()
            finally:
                writer.close()
            handled, value = _parse_control_reply(line)
            if handled:
                await self.close()
                return value
        if not self.local:
            from ..server import Session

            self.local = Session(load_config())
        return await self.local.call(op, **args)

    def call_sync(self, op, _on_dispatched=None, **args):
        import socket

        port_env = os.getenv("SKYDRIFT_PORT")
        payload = json.dumps(dict(op=op, **args)).encode("utf-8") + b"\n"
        try:
            for path in [socket_path(int(port_env))] if port_env else control_sockets():
                sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                try:
                    sock.connect(str(path))
                except (FileNotFoundError, ConnectionRefusedError, OSError):
                    sock.close()
                    continue
                try:
                    sock.sendall(payload)
                    if _on_dispatched is not None:
                        _on_dispatched()
                        _on_dispatched = None
                    with sock.makefile("rb") as reader:
                        line = reader.readline()
                finally:
                    sock.close()
                handled, value = _parse_control_reply(line)
                if handled:
                    self.close_sync()
                    return value
            import asyncio

            loop, local = self._ensure_local_sync()
            fut = asyncio.run_coroutine_threadsafe(local.call(op, **args), loop)
            if _on_dispatched is not None:
                _on_dispatched()
                _on_dispatched = None
            return fut.result()
        finally:
            if _on_dispatched is not None:
                _on_dispatched()


_TOOL_SPECS = [
    {
        "name": "skydrift_observe",
        "description": "See the latest screen and current action state. Call this before using pixel coordinates.",
        "inputSchema": {
            "properties": {},
            "title": "skydrift_observeArguments",
            "type": "object",
        },
    },
    {
        "name": "skydrift_run_task",
        "description": (
            'Start with plain language, e.g. "Circle the Search button". Use the returned ID with\n'
            "        skydrift_task_status. Omit model and mode overrides to use the app's settings."
        ),
        "inputSchema": {
            "properties": {
                "text": {"title": "Text", "type": "string"},
                "mode": {
                    "anyOf": [
                        {"enum": list(_VALID_MODES), "type": "string"},
                        {"type": "null"},
                    ],
                    "default": None,
                    "title": "Mode",
                },
                "provider": {
                    "anyOf": [{"type": "string"}, {"type": "null"}],
                    "default": None,
                    "title": "Provider",
                },
                "decider": {
                    "anyOf": [{"type": "string"}, {"type": "null"}],
                    "default": None,
                    "title": "Decider",
                },
            },
            "required": ["text"],
            "title": "skydrift_run_taskArguments",
            "type": "object",
        },
    },
    {
        "name": "skydrift_task_status",
        "description": "Look up one task by numeric ID, including notes and completion state.",
        "inputSchema": {
            "properties": {"id": {"title": "Id", "type": "integer"}},
            "required": ["id"],
            "title": "skydrift_task_statusArguments",
            "type": "object",
        },
    },
    {
        "name": "skydrift_tasks",
        "description": "List this session's active, queued, done and stopped tasks.",
        "inputSchema": {
            "properties": {},
            "title": "skydrift_tasksArguments",
            "type": "object",
        },
        "outputSchema": {
            "properties": {
                "result": {
                    "items": {"additionalProperties": True, "type": "object"},
                    "title": "Result",
                    "type": "array",
                }
            },
            "required": ["result"],
            "title": "skydrift_tasksOutput",
            "type": "object",
        },
    },
    {
        "name": "skydrift_act",
        "description": (
            'Run known commands, e.g. ["circle 100 80 180 40"]. Coordinates use the latest observed\n'
            "        JPEG. Returns one outcome per attempted command. The current mode and safety checks apply."
        ),
        "inputSchema": {
            "properties": {
                "lines": {
                    "items": {"type": "string"},
                    "title": "Lines",
                    "type": "array",
                }
            },
            "required": ["lines"],
            "title": "skydrift_actArguments",
            "type": "object",
        },
        "outputSchema": {
            "properties": {
                "result": {
                    "items": {"type": "string"},
                    "title": "Result",
                    "type": "array",
                }
            },
            "required": ["result"],
            "title": "skydrift_actOutput",
            "type": "object",
        },
    },
    {
        "name": "skydrift_decide",
        "description": "Ask predicate, choice (options) or score (levels) questions about the screen without acting.",
        "inputSchema": {
            "$defs": {
                "Decision": {
                    "properties": {
                        "name": {"title": "Name", "type": "string"},
                        "kind": {
                            "enum": list(_VALID_DECISION_KINDS),
                            "title": "Kind",
                            "type": "string",
                        },
                        "instructions": {"title": "Instructions", "type": "string"},
                        "options": {
                            "anyOf": [
                                {"items": {"type": "string"}, "type": "array"},
                                {"type": "null"},
                            ],
                            "default": None,
                            "title": "Options",
                        },
                        "levels": {
                            "anyOf": [
                                {"maximum": 10, "minimum": 2, "type": "integer"},
                                {"type": "null"},
                            ],
                            "default": None,
                            "title": "Levels",
                        },
                    },
                    "required": ["name", "kind", "instructions"],
                    "title": "Decision",
                    "type": "object",
                }
            },
            "properties": {
                "questions": {
                    "items": {"$ref": "#/$defs/Decision"},
                    "title": "Questions",
                    "type": "array",
                }
            },
            "required": ["questions"],
            "title": "skydrift_decideArguments",
            "type": "object",
        },
        "outputSchema": {
            "properties": {
                "result": {
                    "items": {"additionalProperties": True, "type": "object"},
                    "title": "Result",
                    "type": "array",
                }
            },
            "required": ["result"],
            "title": "skydrift_decideOutput",
            "type": "object",
        },
    },
    {
        "name": "skydrift_stop",
        "description": "Cancel the current task and pending commands. A fresh frame is required to resume.",
        "inputSchema": {
            "properties": {},
            "title": "skydrift_stopArguments",
            "type": "object",
        },
    },
    {
        "name": "skydrift_set_mode",
        "description": "Select a supported input mode while idle. Only the app can grant drive consent.",
        "inputSchema": {
            "properties": {
                "mode": {"enum": list(_VALID_MODES), "title": "Mode", "type": "string"}
            },
            "required": ["mode"],
            "title": "skydrift_set_modeArguments",
            "type": "object",
        },
    },
]


def _validate_decision(item: object) -> dict:
    if not isinstance(item, dict):
        raise ValueError("Each question must be an object")
    name = item.get("name")
    kind = item.get("kind")
    instructions = item.get("instructions")
    if not isinstance(name, str) or not isinstance(instructions, str):
        raise ValueError("Question requires string 'name' and 'instructions'")
    if kind not in _VALID_DECISION_KINDS:
        raise ValueError(f"Question 'kind' must be one of {_VALID_DECISION_KINDS}")
    options = item.get("options")
    if options is not None:
        if not isinstance(options, list) or not all(isinstance(o, str) for o in options):
            raise ValueError("Question 'options' must be a list of strings or null")
    levels = item.get("levels")
    if levels is not None:
        if isinstance(levels, bool) or not isinstance(levels, int) or not (2 <= levels <= 10):
            raise ValueError("Question 'levels' must be an integer between 2 and 10")
    return {
        "name": name,
        "kind": kind,
        "instructions": instructions,
        "options": options,
        "levels": levels,
    }


def _list_tool_result(items: list) -> dict:
    content = [
        {
            "type": "text",
            "text": item if isinstance(item, str) else json.dumps(item, indent=2),
        }
        for item in items
    ]
    return {"content": content, "structuredContent": {"result": items}, "isError": False}


def _call_stdio_tool(bridge: Bridge, name: str, args: dict, on_dispatched=None) -> dict:
    def _invoke(op: str, **kwargs):
        if on_dispatched is not None and isinstance(bridge, Bridge):
            return bridge.call_sync(op, _on_dispatched=on_dispatched, **kwargs)
        if on_dispatched is not None:
            on_dispatched()
        return bridge.call_sync(op, **kwargs)

    if name == "skydrift_observe":
        data = dict(_invoke("observe"))
        jpeg = data.pop("jpeg")
        return {
            "content": [
                {"type": "text", "text": json.dumps(data)},
                {"type": "image", "data": jpeg, "mimeType": "image/jpeg"},
            ],
            "isError": False,
        }
    if name == "skydrift_run_task":
        text = args.get("text")
        if not isinstance(text, str):
            raise ValueError("'text' must be a string")
        mode = args.get("mode")
        if mode is not None and mode not in _VALID_MODES:
            raise ValueError(f"'mode' must be one of {_VALID_MODES}")
        provider = args.get("provider")
        if provider is not None and not isinstance(provider, str):
            raise ValueError("'provider' must be a string or null")
        decider = args.get("decider")
        if decider is not None and not isinstance(decider, str):
            raise ValueError("'decider' must be a string or null")
        result = _invoke("run_task", text=text, mode=mode, provider=provider, decider=decider)
        return {"content": [{"type": "text", "text": json.dumps(result)}], "isError": False}
    if name == "skydrift_task_status":
        task_id = args.get("id")
        if isinstance(task_id, bool) or not isinstance(task_id, int):
            raise ValueError("'id' must be an integer")
        result = _invoke("task_status", id=task_id)
        return {"content": [{"type": "text", "text": json.dumps(result)}], "isError": False}
    if name == "skydrift_tasks":
        result = _invoke("tasks")
        return _list_tool_result(result)
    if name == "skydrift_act":
        lines = args.get("lines")
        if not isinstance(lines, list) or not all(isinstance(line, str) for line in lines):
            raise ValueError("'lines' must be a list of strings")
        result = _invoke("act", lines=lines)
        return _list_tool_result(result)
    if name == "skydrift_decide":
        questions = args.get("questions")
        if not isinstance(questions, list):
            raise ValueError("'questions' must be a list")
        normalized = [_validate_decision(q) for q in questions]
        result = _invoke("decide", questions=normalized)
        return _list_tool_result(result)
    if name == "skydrift_stop":
        result = _invoke("stop")
        return {"content": [{"type": "text", "text": json.dumps(result)}], "isError": False}
    if name == "skydrift_set_mode":
        mode = args.get("mode")
        if mode not in _VALID_MODES:
            raise ValueError(f"'mode' must be one of {_VALID_MODES}")
        result = _invoke("set_mode", mode=mode)
        return {"content": [{"type": "text", "text": json.dumps(result)}], "isError": False}
    raise ValueError(f"Unknown tool: {name}")


def _handle_jsonrpc_message(bridge: Bridge, msg: object, on_dispatched=None) -> dict | None:
    if not isinstance(msg, dict) or not isinstance(msg.get("method"), str):
        req_id = msg.get("id") if isinstance(msg, dict) else None
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32600, "message": "Invalid Request"},
        }
    method = msg["method"]
    has_id = "id" in msg
    req_id = msg.get("id")
    params = msg.get("params")

    if not has_id:
        return None

    if method == "initialize":
        requested = params.get("protocolVersion") if isinstance(params, dict) else None
        if requested is not None and not isinstance(requested, str):
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": "Invalid params: 'protocolVersion' must be a string"},
            }
        version = requested if requested in _SUPPORTED_PROTOCOL_VERSIONS else _DEFAULT_PROTOCOL_VERSION
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": version,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "skydrift", "version": __version__},
            },
        }
    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": _TOOL_SPECS}}
    if method == "tools/call":
        if not isinstance(params, dict) or not isinstance(params.get("name"), str):
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": "Invalid params: expected object with 'name'"},
            }
        tool_args = params.get("arguments")
        if tool_args is None:
            tool_args = {}
        elif not isinstance(tool_args, dict):
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": "Invalid params: 'arguments' must be an object"},
            }
        try:
            result = _call_stdio_tool(bridge, params["name"], tool_args, on_dispatched=on_dispatched)
        except Exception as exc:
            result = {"content": [{"type": "text", "text": str(exc)}], "isError": True}
        return {"jsonrpc": "2.0", "id": req_id, "result": result}

    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def _serve_stdio(bridge=None, stdin=None, stdout=None):
    """Lightweight stdlib JSON-RPC 2.0 stdio loop for `skydrift mcp`."""
    bridge = bridge or Bridge()
    in_stream = stdin if stdin is not None else sys.stdin.buffer
    out_stream = stdout if stdout is not None else sys.stdout.buffer
    write_lock = None
    in_flight = []
    broken_pipe = False

    def write_response(payload: dict) -> None:
        nonlocal broken_pipe
        raw = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
        if write_lock is not None:
            with write_lock:
                if broken_pipe:
                    return
                try:
                    out_stream.write(raw)
                    out_stream.flush()
                except BrokenPipeError:
                    broken_pipe = True
        else:
            out_stream.write(raw)
            out_stream.flush()

    def dispatch_tool_call(msg: dict) -> None:
        nonlocal write_lock
        import threading

        if write_lock is None:
            write_lock = threading.Lock()
        # Prune completed worker threads to keep the list bounded.
        in_flight[:] = [t for t in in_flight if t.is_alive()]

        dispatched = threading.Event()

        def _worker():
            try:
                response = _handle_jsonrpc_message(bridge, msg, on_dispatched=dispatched.set)
                if response is not None:
                    write_response(response)
            finally:
                dispatched.set()

        worker = threading.Thread(target=_worker, daemon=True)
        in_flight.append(worker)
        worker.start()
        # Preserve request arrival order (e.g. act before stop) without blocking on completion.
        dispatched.wait(timeout=0.5)

    try:
        while not broken_pipe:
            line = in_stream.readline()
            if not line:
                break
            if isinstance(line, str):
                line_bytes = line.encode("utf-8")
            else:
                line_bytes = line
            if not line_bytes.strip():
                continue
            try:
                msg = json.loads(line_bytes.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                write_response(
                    {
                        "jsonrpc": "2.0",
                        "id": None,
                        "error": {"code": -32700, "message": "Parse error"},
                    }
                )
                continue
            if isinstance(msg, dict) and msg.get("method") == "tools/call" and "id" in msg:
                dispatch_tool_call(msg)
                continue
            response = _handle_jsonrpc_message(bridge, msg)
            if response is not None:
                write_response(response)
    except (BrokenPipeError, KeyboardInterrupt):
        broken_pipe = True
    finally:
        if not broken_pipe:
            for worker in in_flight:
                worker.join()
        bridge.close_sync()


def _load_sdk_types():
    import hmac
    from typing import Literal
    from mcp.server.fastmcp import FastMCP
    from mcp.server.fastmcp.server import Settings
    from mcp.types import ImageContent, TextContent
    from pydantic import BaseModel, Field
    from starlette.responses import Response

    Mode = Literal["dry-run", "background", "drive"]

    class LocalHTTP(FastMCP):
        def streamable_http_app(self):
            token = os.environ.get("SKYDRIFT_MCP_TOKEN", "")
            if len(token) < 32 or not token.isascii() or not token.isprintable() or " " in token:
                raise ValueError("Set SKYDRIFT_MCP_TOKEN to a random token (32+ printable ASCII characters, no spaces)")
            expected = ("Bearer " + token).encode()
            app = super().streamable_http_app()

            def authenticate(next_app):
                async def handle(scope, receive, send):
                    if scope["type"] == "http":
                        values = [v for k, v in scope["headers"] if k.lower() == b"authorization"]
                        if len(values) != 1 or not hmac.compare_digest(values[0], expected):
                            return await Response(status_code=401, headers={"WWW-Authenticate": "Bearer"})(scope, receive, send)
                    await next_app(scope, receive, send)
                return handle

            app.add_middleware(authenticate)
            return app

    class Decision(BaseModel):
        name: str
        kind: Literal["predicate", "choice", "score"]
        instructions: str
        options: list[str] | None = None
        levels: int | None = Field(None, ge=2, le=10)

    return FastMCP, Settings, ImageContent, TextContent, LocalHTTP, Decision, Mode


def __getattr__(name):
    if name in ("LocalHTTP", "Decision", "Mode"):
        _, _, _, _, local_http, decision, mode = _load_sdk_types()
        globals()["LocalHTTP"] = local_http
        globals()["Decision"] = decision
        globals()["Mode"] = mode
        return globals()[name]
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")


def build(bridge=None, host="127.0.0.1", port=8766, *, http=False):
    from contextlib import asynccontextmanager

    FastMCP, Settings, ImageContent, TextContent, LocalHTTP, Decision, Mode = _load_sdk_types()
    bridge = bridge or Bridge()

    @asynccontextmanager
    async def lifespan(server):
        try:
            yield {}
        finally:
            await bridge.close()

    # Resolve the SDK lifespan forward reference before settings validation.
    Settings.model_rebuild()
    server = LocalHTTP if http else FastMCP
    m = server(
        "skydrift",
        host=host,
        port=port,
        stateless_http=http,
        lifespan=None if http else lifespan,
    )

    @m.tool()
    async def skydrift_observe():
        """See the latest screen and current action state. Call this before using pixel coordinates."""
        data = await bridge.call("observe")
        jpeg = data.pop("jpeg")
        return [
            TextContent(type="text", text=json.dumps(data)),
            ImageContent(type="image", data=jpeg, mimeType="image/jpeg"),
        ]

    @m.tool()
    async def skydrift_run_task(
        text: str,
        mode: Mode | None = None,
        provider: str | None = None,
        decider: str | None = None,
    ) -> dict:
        """Start with plain language, e.g. "Circle the Search button". Use the returned ID with
        skydrift_task_status. Omit model and mode overrides to use the app's settings."""
        return await bridge.call(
            "run_task", text=text, mode=mode, provider=provider, decider=decider
        )

    @m.tool()
    async def skydrift_task_status(id: int) -> dict:
        """Look up one task by numeric ID, including notes and completion state."""
        return await bridge.call("task_status", id=id)

    @m.tool()
    async def skydrift_tasks() -> list[dict]:
        """List this session's active, queued, done and stopped tasks."""
        return await bridge.call("tasks")

    @m.tool()
    async def skydrift_act(lines: list[str]) -> list[str]:
        """Run known commands, e.g. ["circle 100 80 180 40"]. Coordinates use the latest observed
        JPEG. Returns one outcome per attempted command. The current mode and safety checks apply."""
        return await bridge.call("act", lines=lines)

    @m.tool()
    async def skydrift_decide(questions: list[Decision]) -> list[dict]:
        """Ask predicate, choice (options) or score (levels) questions about the screen without acting."""
        return await bridge.call(
            "decide", questions=[q.model_dump() for q in questions]
        )

    @m.tool()
    async def skydrift_stop() -> dict:
        """Cancel the current task and pending commands. A fresh frame is required to resume."""
        return await bridge.call("stop")

    @m.tool()
    async def skydrift_set_mode(mode: Mode) -> dict:
        """Select a supported input mode while idle. Only the app can grant drive consent."""
        return await bridge.call("set_mode", mode=mode)

    return m


def run(http):
    if not http:
        return _serve_stdio()
    import asyncio

    host, port = http.rsplit(":", 1)
    if host != "127.0.0.1":
        raise ValueError("MCP HTTP requires 127.0.0.1")

    async def serve_http():
        # A shared local brain must survive individual stateless HTTP requests.
        bridge = Bridge()
        try:
            await build(bridge, host, int(port), http=True).run_streamable_http_async()
        finally:
            await bridge.close()

    asyncio.run(serve_http())
