"""WebSocket sessions and an owner-only local control channel."""

import asyncio
import hmac
import json
import os
import signal
import socket
import struct
import threading
import time
from contextlib import suppress
from pathlib import Path

from websockets.asyncio.server import serve as listen
from websockets.exceptions import ConnectionClosed

from .dispatch import DryRunOnly
from .session import Session
from .planner_policy import PlannerBlocked, PlannerPolicy


# OpenSkyDiver.app sets this to "1" and holds the write end of our stdin. When the
# app dies, even by `kill -9`, the kernel closes that pipe and stdin reads end of file.
EXIT_WITH_PARENT = "SKYDRIFT_EXIT_WITH_PARENT"


def socket_path(port):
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


def remove_dead_sockets(directory):
    """Delete the control sockets of brains that were killed. A young one may
    belong to a brain that is just starting, so it stays."""
    for path in directory.glob("control-*.sock"):
        with suppress(OSError):
            if path.is_symlink() or time.time() - path.stat().st_mtime < 60:
                continue
            with socket.socket(socket.AF_UNIX) as probe:
                probe.settimeout(0.2)
                try:
                    probe.connect(str(path))
                except ConnectionRefusedError:
                    path.unlink()


class Hub:
    def __init__(self, cfg, app_consent=None):
        self.cfg = cfg
        self.planner_policy = PlannerPolicy(app_consent) if app_consent is not None else None
        self.sessions = set()

    async def websocket(self, ws):
        token = os.environ.get("SKYDRIFT_TOKEN", "")
        if token:
            headers = getattr(ws.request, "headers", None)
            if headers is None:
                auth_values = []
            elif hasattr(headers, "get_all"):
                auth_values = headers.get_all("Authorization")
            else:
                val = headers.get("Authorization")
                auth_values = [val] if val is not None else []
            expected = f"Bearer {token}"
            if len(auth_values) != 1 or not hmac.compare_digest(auth_values[0], expected):
                await ws.close(1008, "unauthorized")
                return
        if ws.request.path != "/v1/session":
            await ws.close(1008, "expected /v1/session")
            return
        s = Session(self.cfg, ws, planner_policy=self.planner_policy)
        try:
            raw = await asyncio.wait_for(ws.recv(), 10)
            if not isinstance(raw, str):
                raise ValueError
            first = json.loads(raw)
            if not isinstance(first["data"], dict):
                raise ValueError
            if first["type"] != "session.create":
                raise ValueError
            await s.create(first["data"])
            self.sessions.add(s)
            async for msg in ws:
                try:
                    await s.receive(msg)
                except PlannerBlocked as exc:
                    await s.emit("error", code="planner_blocked", message=str(exc))
                except DryRunOnly as exc:
                    s.log_fault("event", exc)
                    await s.emit("error", code="dry_run_only", message=str(exc))
                except (
                    ValueError,
                    TypeError,
                    KeyError,
                    AttributeError,
                    RecursionError,
                    OverflowError,
                    SyntaxError,
                    struct.error,
                    OSError,
                ) as exc:
                    s.log_fault("event", exc)
                    await s.emit(
                        "error",
                        code="bad_event",
                        message="Invalid event or busy session",
                    )
        except (ValueError, TypeError, KeyError, IndexError, RecursionError, TimeoutError):
            await ws.close(1008, "invalid session.create or missing consent")
        except ConnectionClosed:
            pass
        finally:
            self.sessions.discard(s)
            await s.close()

    async def control(self, reader, writer):
        try:
            req = json.loads(await asyncio.wait_for(reader.readline(), 5))
            if not self.sessions:
                result = {"offline": True}
            elif len(self.sessions) > 1:
                raise ValueError("connect only one app for MCP control")
            else:
                result = {"value": await next(iter(self.sessions)).call(**req)}
        except ValueError as exc:
            result = {"error": str(exc)}
        except Exception:
            result = {"error": "control request failed"}
        try:
            writer.write(json.dumps(result).encode() + b"\n")
            await writer.drain()
        except ConnectionError:
            pass  # the caller hung up
        finally:
            writer.close()


async def serve(host, port, cfg):
    watch_parent = os.environ.pop(EXIT_WITH_PARENT, "") == "1"  # pop: not for our own children
    app_consent = os.environ.pop("SKYDRIFT_APP_PLANNER_CONSENT", None)
    if app_consent is not None and (not watch_parent or not os.environ.get("SKYDRIFT_TOKEN")
                                    or host not in {"127.0.0.1", "::1", "localhost"}):
        raise ValueError("The app-managed planner requires a private loopback brain.")
    hub = Hub(cfg, app_consent)
    async with listen(hub.websocket, host, port, max_size=8 << 20, origins=[None]) as server:
        actual_port = server.sockets[0].getsockname()[1] if server.sockets else port
        sock = socket_path(actual_port)
        active = sock.parent / "control-active.sock"
        tmp_link = sock.parent / f".control-active-{os.getpid()}.sock"

        def remove_sockets():
            with suppress(OSError):
                sock.unlink(missing_ok=True)
                if active.is_symlink() and os.readlink(active) == sock.name:
                    active.unlink(missing_ok=True)

        def terminate():  # the app stops its brain this way; Python would skip `finally`
            remove_sockets()
            loop.remove_signal_handler(signal.SIGTERM)
            signal.raise_signal(signal.SIGTERM)

        def parent_gone():
            if not os.read(0, 4096):
                loop.remove_reader(0)
                terminate()

        loop = asyncio.get_running_loop()
        async with await asyncio.start_unix_server(hub.control, sock):
            if threading.current_thread() is threading.main_thread():
                loop.add_signal_handler(signal.SIGTERM, terminate)
                if watch_parent:
                    try:
                        loop.add_reader(0, parent_gone)
                    except (OSError, ValueError) as exc:  # /dev/null on macOS
                        print(f"note: cannot watch stdin for the app's exit ({exc})", flush=True)
            try:
                remove_dead_sockets(sock.parent)
                tmp_link.unlink(missing_ok=True)
                os.symlink(sock.name, tmp_link)
                os.replace(tmp_link, active)
                print(f"SKYDRIFT_READY port={actual_port}", flush=True)
                await asyncio.Future()
            finally:
                loop.remove_signal_handler(signal.SIGTERM)
                if watch_parent:
                    loop.remove_reader(0)
                remove_sockets()
