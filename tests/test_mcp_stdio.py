"""Unit and regression tests for the lightweight stdlib `skydrift mcp` stdio server."""
from __future__ import annotations

import asyncio
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import pytest

import skydrift.mcp as mcp_mod
from skydrift.config import Config
from skydrift.mcp import Bridge, _serve_stdio, build


def _start_unix_brain(sock_path: Path, handler):
    """Run a threaded AF_UNIX server calling handler(req_dict, conn)."""
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(str(sock_path))
    srv.listen(8)
    srv.settimeout(0.1)
    stop_event = threading.Event()

    def loop():
        while not stop_event.is_set():
            try:
                conn, _ = srv.accept()
            except TimeoutError:
                continue
            except OSError:
                break
            with conn:
                data = b""
                while b"\n" not in data:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    data += chunk
                req = json.loads(data.decode("utf-8")) if data.strip() else None
                handler(req, conn)

    thread = threading.Thread(target=loop, daemon=True)
    thread.start()
    return srv, stop_event, thread


def _run_stdio_lines(lines: list[bytes], bridge: Bridge | None = None) -> list[dict]:
    stdin = io.BytesIO(b"\n".join(lines) + b"\n")
    stdout = io.BytesIO()
    _serve_stdio(bridge=bridge, stdin=stdin, stdout=stdout)
    out_lines = [line for line in stdout.getvalue().decode("utf-8").splitlines() if line.strip()]
    return [json.loads(line) for line in out_lines]


def test_stdio_initialize_ping_and_tools_list_parity():
    responses = _run_stdio_lines(
        [
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": {"protocolVersion": "2024-11-05", "capabilities": {}},
                }
            ).encode(),
            json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}).encode(),
            json.dumps({"jsonrpc": "2.0", "id": 2, "method": "ping"}).encode(),
            json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": {}}).encode(),
        ]
    )
    assert len(responses) == 3  # notification produces no response
    init_resp, ping_resp, list_resp = responses

    assert init_resp["id"] == 1
    assert init_resp["result"]["protocolVersion"] == "2024-11-05"
    assert init_resp["result"]["serverInfo"]["name"] == "skydrift"
    assert "tools" in init_resp["result"]["capabilities"]

    assert ping_resp == {"jsonrpc": "2.0", "id": 2, "result": {}}

    stdio_tools = list_resp["result"]["tools"]
    sdk_tools = asyncio.run(build().list_tools())
    assert [t["name"] for t in stdio_tools] == [t.name for t in sdk_tools]
    for stdio_tool, sdk_tool in zip(stdio_tools, sdk_tools):
        assert " ".join(stdio_tool["description"].split()) == " ".join(
            (sdk_tool.description or "").split()
        )
        assert stdio_tool["inputSchema"] == sdk_tool.inputSchema
        assert stdio_tool.get("outputSchema") == sdk_tool.outputSchema


def test_stdio_tools_call_forwards_all_tools_over_unix_socket(monkeypatch):
    seen: list[dict] = []

    def handler(req, conn):
        seen.append(req)
        op = req["op"]
        if op == "observe":
            reply = {"value": {"mode": "background", "jpeg": "AAAA"}}
        elif op == "run_task":
            reply = {"value": {"task_id": 7}}
        elif op == "task_status":
            reply = {"value": {"id": req["id"], "state": "done"}}
        elif op == "tasks":
            reply = {"value": [{"id": 7, "state": "done"}, {"id": 8, "state": "active"}]}
        elif op == "act":
            reply = {"value": ["circle 10 20 30 40 (ok)", "wait 10 (ok)"]}
        elif op == "decide":
            reply = {"value": [{"name": "ok", "probability": 0.9}]}
        elif op == "stop":
            reply = {"value": {"stopped": True}}
        elif op == "set_mode":
            reply = {"value": {"mode": req["mode"]}}
        else:
            reply = {"error": f"unexpected op {op}"}
        conn.sendall((json.dumps(reply) + "\n").encode("utf-8"))

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="osd-stdio-") as d:
        sock = Path(d) / "control-active.sock"
        monkeypatch.delenv("SKYDRIFT_PORT", raising=False)
        monkeypatch.setattr(mcp_mod, "control_sockets", lambda: [sock])
        srv, stop_ev, thr = _start_unix_brain(sock, handler)
        try:
            calls = [
                ("skydrift_observe", {}),
                ("skydrift_run_task", {"text": "Circle Search"}),
                ("skydrift_task_status", {"id": 7}),
                ("skydrift_tasks", {}),
                ("skydrift_act", {"lines": ["circle 10 20 30 40"]}),
                (
                    "skydrift_decide",
                    {"questions": [{"name": "ok", "kind": "predicate", "instructions": "Ready?"}]},
                ),
                ("skydrift_stop", {}),
                ("skydrift_set_mode", {"mode": "background"}),
            ]
            reqs = [
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": idx,
                        "method": "tools/call",
                        "params": {"name": name, "arguments": args},
                    }
                ).encode()
                for idx, (name, args) in enumerate(calls, 1)
            ]
            responses = _run_stdio_lines(reqs)
        finally:
            stop_ev.set()
            srv.close()
            thr.join(timeout=2)

    assert len(responses) == len(calls)
    by_id = {r["id"]: r for r in responses}
    seen_by_op = {req["op"]: req for req in seen}
    assert all(not r["result"]["isError"] for r in responses)

    # skydrift_observe returns text + image/jpeg
    obs_content = by_id[1]["result"]["content"]
    assert obs_content[0]["type"] == "text"
    assert json.loads(obs_content[0]["text"]) == {"mode": "background"}
    assert obs_content[1] == {"type": "image", "data": "AAAA", "mimeType": "image/jpeg"}

    # skydrift_run_task leaves mode=None by default so app settings apply
    assert seen_by_op["run_task"] == {
        "op": "run_task",
        "text": "Circle Search",
        "mode": None,
        "provider": None,
        "decider": None,
    }
    # List-returning tools match FastMCP: one text block per item + structuredContent.result
    tasks_res = by_id[4]["result"]
    assert [json.loads(c["text"]) for c in tasks_res["content"]] == [
        {"id": 7, "state": "done"},
        {"id": 8, "state": "active"},
    ]
    assert tasks_res["structuredContent"] == {
        "result": [{"id": 7, "state": "done"}, {"id": 8, "state": "active"}]
    }

    act_res = by_id[5]["result"]
    assert [c["text"] for c in act_res["content"]] == [
        "circle 10 20 30 40 (ok)",
        "wait 10 (ok)",
    ]
    assert act_res["structuredContent"] == {
        "result": ["circle 10 20 30 40 (ok)", "wait 10 (ok)"]
    }

    decide_res = by_id[6]["result"]
    assert [json.loads(c["text"]) for c in decide_res["content"]] == [
        {"name": "ok", "probability": 0.9}
    ]
    assert decide_res["structuredContent"] == {"result": [{"name": "ok", "probability": 0.9}]}

    # skydrift_decide normalizes Decision defaults
    assert seen_by_op["decide"] == {
        "op": "decide",
        "questions": [
            {
                "name": "ok",
                "kind": "predicate",
                "instructions": "Ready?",
                "options": None,
                "levels": None,
            }
        ],
    }


def test_stdio_bad_conditions_dropped_socket_and_slow_socket(monkeypatch):
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="osd-bad-") as d:
        dropped = Path(d) / "control-active.sock"
        backup = Path(d) / "control-40002.sock"
        backup_called = []

        def drop_handler(_req, _conn):
            return  # close immediately without replying

        def backup_handler(_req, conn):
            backup_called.append(True)
            conn.sendall(b'{"value":{"stopped":true}}\n')

        monkeypatch.delenv("SKYDRIFT_PORT", raising=False)
        monkeypatch.setattr(mcp_mod, "control_sockets", lambda: [dropped, backup])
        srv1, stop1, thr1 = _start_unix_brain(dropped, drop_handler)
        srv2, stop2, thr2 = _start_unix_brain(backup, backup_handler)
        try:
            responses = _run_stdio_lines(
                [
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 1,
                            "method": "tools/call",
                            "params": {"name": "skydrift_stop", "arguments": {}},
                        }
                    ).encode()
                ]
            )
        finally:
            stop1.set()
            stop2.set()
            srv1.close()
            srv2.close()
            thr1.join(timeout=2)
            thr2.join(timeout=2)

    assert responses[0]["result"]["isError"] is True
    assert "stopped before it answered" in responses[0]["result"]["content"][0]["text"]
    assert backup_called == []  # must not retry a request that may have already run

    # Slow socket completes cleanly
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="osd-slow-") as d:
        slow = Path(d) / "control-active.sock"

        def slow_handler(_req, conn):
            time.sleep(0.05)
            conn.sendall(b'{"value":{"stopped":true}}\n')

        monkeypatch.setattr(mcp_mod, "control_sockets", lambda: [slow])
        srv, stop_ev, thr = _start_unix_brain(slow, slow_handler)
        try:
            responses = _run_stdio_lines(
                [
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 2,
                            "method": "tools/call",
                            "params": {"name": "skydrift_stop", "arguments": {}},
                        }
                    ).encode()
                ]
            )
        finally:
            stop_ev.set()
            srv.close()
            thr.join(timeout=2)

    assert responses[0]["result"]["isError"] is False
    assert json.loads(responses[0]["result"]["content"][0]["text"]) == {"stopped": True}


def test_stdio_malformed_json_invalid_requests_and_validation_errors():
    responses = _run_stdio_lines(
        [
            b"",
            b"{not valid json",
            b"[1, 2, 3]",
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": 0,
                    "method": "initialize",
                    "params": {"protocolVersion": ["2024-11-05"]},
                }
            ).encode(),
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "unknown/method"}).encode(),
            json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {}}).encode(),
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {"name": "skydrift_unknown", "arguments": {}},
                }
            ).encode(),
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {
                        "name": "skydrift_decide",
                        "arguments": {
                            "questions": [
                                {"name": "q", "kind": "score", "instructions": "rate", "levels": 99}
                            ]
                        },
                    },
                }
            ).encode(),
            json.dumps({"jsonrpc": "2.0", "id": 5, "method": "ping"}).encode(),
        ]
    )
    by_id = {r["id"]: r for r in responses if r.get("id") is not None}
    assert responses[0]["error"]["code"] == -32700  # Parse error
    assert responses[1]["error"]["code"] == -32600  # Invalid Request
    assert by_id[0]["error"]["code"] == -32602  # Invalid initialize protocolVersion
    assert by_id[1]["error"]["code"] == -32601  # Method not found
    assert by_id[2]["error"]["code"] == -32602  # Invalid params
    assert by_id[3]["result"]["isError"] is True  # Unknown tool
    assert by_id[4]["result"]["isError"] is True  # Validation error (levels out of range)
    assert by_id[5] == {"jsonrpc": "2.0", "id": 5, "result": {}}  # Server stayed alive


def test_stdio_stop_runs_concurrently_while_act_is_in_flight(monkeypatch):
    """`skydrift_stop` must not wait behind an in-flight `skydrift_act` batch."""
    act_started = threading.Event()
    stop_received = threading.Event()

    def handle_conn(conn):
        with conn:
            data = b""
            while b"\n" not in data:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
            req = json.loads(data.decode("utf-8"))
            if req["op"] == "act":
                act_started.set()
                cancelled = stop_received.wait(timeout=3.0)
                reply = {"value": ["cancelled" if cancelled else "timed_out"]}
            elif req["op"] == "stop":
                stop_received.set()
                reply = {"value": {"stopped": True}}
            else:
                reply = {"error": f"unexpected {req['op']}"}
            conn.sendall((json.dumps(reply) + "\n").encode("utf-8"))

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="osd-conc-") as d:
        sock = Path(d) / "control-active.sock"
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(str(sock))
        srv.listen(8)
        srv.settimeout(0.1)
        stop_ev = threading.Event()

        def accept_loop():
            while not stop_ev.is_set():
                try:
                    conn, _ = srv.accept()
                except TimeoutError:
                    continue
                except OSError:
                    break
                threading.Thread(target=handle_conn, args=(conn,), daemon=True).start()

        thr = threading.Thread(target=accept_loop, daemon=True)
        thr.start()
        monkeypatch.delenv("SKYDRIFT_PORT", raising=False)
        monkeypatch.setattr(mcp_mod, "control_sockets", lambda: [sock])
        try:
            responses = _run_stdio_lines(
                [
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 1,
                            "method": "tools/call",
                            "params": {"name": "skydrift_act", "arguments": {"lines": ["wait 1000"]}},
                        }
                    ).encode(),
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 2,
                            "method": "tools/call",
                            "params": {"name": "skydrift_stop", "arguments": {}},
                        }
                    ).encode(),
                ]
            )
        finally:
            stop_ev.set()
            srv.close()
            thr.join(timeout=2)

    assert act_started.is_set() and stop_received.is_set()
    by_id = {r["id"]: r for r in responses}
    assert by_id[2]["result"]["isError"] is False
    assert by_id[1]["result"]["content"][0]["text"] == "cancelled"


def test_stdio_broken_pipe_exits_cleanly():
    class BrokenStdout:
        def write(self, _data):
            raise BrokenPipeError

        def flush(self):
            raise BrokenPipeError

    stdin = io.BytesIO(b'{"jsonrpc":"2.0","id":1,"method":"ping"}\n')
    _serve_stdio(stdin=stdin, stdout=BrokenStdout())


def test_stdio_cold_start_avoids_heavy_imports():
    """Subprocess regression test: `skydrift mcp` stdio must not import FastMCP, pydantic,
    starlette, uvicorn, asyncio, websockets, or skydrift.server during initialize + tools/list."""
    probe = """
import atexit, json, sys
forbidden = ("mcp", "pydantic", "starlette", "uvicorn", "asyncio", "websockets", "skydrift.server")
def report():
    loaded = [m for m in forbidden if m in sys.modules]
    sys.stderr.write("FORBIDDEN=" + json.dumps(loaded) + "\\n")
atexit.register(report)
from skydrift.cli import main
sys.exit(main(["mcp"]))
"""
    proc = subprocess.Popen(
        [sys.executable, "-c", probe],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert proc.stdin is not None and proc.stdout is not None and proc.stderr is not None
    payload = (
        '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{}}}\n'
        '{"jsonrpc":"2.0","method":"notifications/initialized"}\n'
        '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}\n'
    ).encode("utf-8")
    out, err = proc.communicate(payload, timeout=10)
    assert proc.returncode == 0
    lines = [json.loads(line) for line in out.decode("utf-8").splitlines() if line.strip()]
    assert len(lines) == 2
    assert len(lines[1]["result"]["tools"]) == 8
    forbidden_line = [
        line for line in err.decode("utf-8").splitlines() if line.startswith("FORBIDDEN=")
    ]
    assert forbidden_line == ["FORBIDDEN=[]"], err.decode("utf-8")


def test_lazy_sdk_exports_and_local_sync_fallback(monkeypatch, tmp_path):
    from skydrift.capture.capturer import Capturer
    from skydrift.types import DisplayGeometry, Frame

    # Lazy exports remain accessible for backwards compatibility.
    assert mcp_mod.Decision.__name__ == "Decision"
    assert mcp_mod.LocalHTTP.__name__ == "LocalHTTP"

    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("SKYDRIFT_PORT", raising=False)
    monkeypatch.setattr(mcp_mod, "socket_path", lambda _: tmp_path / "unused.sock")
    monkeypatch.setattr(mcp_mod, "active_socket_path", lambda: tmp_path / "unused-active.sock")
    monkeypatch.setattr(mcp_mod, "load_config", lambda: Config(provider="fake", decider="fake"))

    display = DisplayGeometry(1, 0, 0, 128, 96, 1)
    monkeypatch.setattr("skydrift.capture.displays.pick_display", lambda _: display)
    monkeypatch.setattr("skydrift.capture.backends.make_backend", lambda *_: None)

    def fake_start(self):
        self.ring.push(Frame(b"\xff\xd8\xff\xd9", 128, 96, 0, display=display))
        return self

    monkeypatch.setattr(Capturer, "start", fake_start)

    bridge = Bridge()
    try:
        assert bridge.call_sync("observe")["mode"] == "dry-run"
        assert "simulated" in bridge.call_sync("act", lines=["click 2 3"])[0]
        # Background tasks started by Session.run_task must keep progressing between calls.
        started = bridge.call_sync("run_task", text="hello")
        task_id = started["task_id"]
        deadline = time.monotonic() + 5.0
        state = None
        while time.monotonic() < deadline:
            status = bridge.call_sync("task_status", id=task_id)
            state = status["state"]
            if state != "active":
                break
            time.sleep(0.05)
        assert state != "active", "standalone Session task stalled between call_sync calls"
    finally:
        bridge.close_sync()


def test_close_sync_cancels_in_flight_standalone_call():
    """Closing the standalone loop when an app brain connects must not hang in-flight calls."""
    started = threading.Event()

    class HangingSession:
        async def call(self, op, **args):
            started.set()
            await asyncio.sleep(30)
            return {}

        async def close(self):
            return None

    bridge = Bridge()
    loop, _ = bridge._ensure_local_sync()
    # Replace local session with one whose call blocks until cancelled.
    bridge.local = HangingSession()
    result_box: list[BaseException] = []

    def run_call():
        try:
            asyncio.run_coroutine_threadsafe(bridge.local.call("decide"), loop).result()
        except BaseException as exc:
            result_box.append(exc)

    worker = threading.Thread(target=run_call, daemon=True)
    worker.start()
    assert started.wait(timeout=2.0)
    bridge.close_sync()
    worker.join(timeout=2.0)
    assert not worker.is_alive(), "in-flight standalone call hung after close_sync"
    assert len(result_box) == 1
