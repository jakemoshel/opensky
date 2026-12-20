"""OpenSkyDiver MCP tools. The app is the only live input backend."""

import asyncio
import hmac
import json
import os
from contextlib import asynccontextmanager, suppress
from pathlib import Path
from typing import Literal

from mcp.server.fastmcp import FastMCP
from mcp.server.fastmcp.server import Settings
from mcp.types import ImageContent, TextContent
from starlette.responses import Response
from pydantic import BaseModel, Field

from ..config import load_config
from ..server import Session, active_socket_path, socket_path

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


def control_sockets():
    """Brains that may have the app connected, likeliest first: the one started
    last, the default port, then the others, newest first."""
    paths = [active_socket_path(), socket_path(8765)]
    others = {}
    for path in Path(paths[0]).parent.glob("control-*.sock"):
        with suppress(OSError):  # its brain may quit right now
            others[path] = path.lstat().st_mtime
    return list(dict.fromkeys([*paths, *sorted(others, key=others.get, reverse=True)]))


class Bridge:
    def __init__(self):
        self.local = None

    async def close(self):
        if self.local:
            await self.local.close()
            self.local = None

    async def call(self, op, **args):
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
                await self.close()
                return response["value"]
            if response.get("offline") is True:
                continue
            raise ValueError("OpenSkyDiver returned an invalid response")
        if not self.local:
            self.local = Session(load_config())
        return await self.local.call(op, **args)


def build(bridge=None, host="127.0.0.1", port=8766, *, http=False):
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
        return build().run()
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
