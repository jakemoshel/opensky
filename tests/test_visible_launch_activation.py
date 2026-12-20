import asyncio
import json

import pytest

from skydrift.commands import parse_line
from skydrift.config import Config
from skydrift.server.dispatch import LAUNCH_CONTEXT_PENDING, WireSink, wait_for_launch_view
from skydrift.server.session import Session
from skydrift.types import Frame


DISPLAY = 9


def frame(s, *, display=DISPLAY, jpeg=b"same visible windows"):
    return s.ring.push(Frame(jpeg, 800, 600, s.clock.now(), meta={"display": display}))


async def foreground(s, app):
    await s.receive(json.dumps({"type": "client.state", "data": {"frontmost_app": app}}))


def session_with_wire(monkeypatch, *, mode="drive", visible="true", ax=False):
    s = Session(Config(provider="ollama:test", decider="local"))
    s.local = False
    s.mode, s.modes, s.consent = mode, {"drive", "background", "dry-run"}, True
    s.cmd_id = "fixture"
    if ax:
        s.capabilities.add("ax.query")
    posted = []

    async def request(_id, kind, _timeout, *, cmds):
        assert kind == "computer.commands"
        posted.extend(item["line"] for item in cmds)
        if len(posted) == 1:
            # Stay on the existing capture to check just the activation fence,
            # not the separate display-following wait after a launch.
            observed = {"app": "Notes"}
            if visible is not None:
                observed["window_visible"] = visible
            return {"ok": True, "observed": observed}
        return {"ok": True}

    monkeypatch.setattr(s, "request", request)
    return s, posted


def test_visible_window_while_old_app_is_frontmost_cannot_receive_drive_keys(monkeypatch):
    async def run():
        s, posted = session_with_wire(monkeypatch)
        open_notes, type_text = parse_line('open_app "Notes"'), parse_line('type "hello"')
        await foreground(s, "Safari")
        first = frame(s)
        try:
            assert (await WireSink(s).execute(open_notes, first)).error is None
            assert s.opened_app == "Notes" and s.state["frontmost_app"] == "Safari"
            newer = frame(s, jpeg=b"old app moved")
            assert (await WireSink(s).execute(type_text, newer)).error == LAUNCH_CONTEXT_PENDING

            await foreground(s, "Notes")
            # Actual activation does not make the older screen safe to use.
            assert (await WireSink(s).execute(type_text, newer)).error == LAUNCH_CONTEXT_PENDING
            current = frame(s, jpeg=newer.jpeg)  # focus changed, the window arrangement did not
            assert (await WireSink(s).execute(type_text, current)).error is None
            assert posted == ['open_app "Notes"', 'type "hello"'] and s.launch_context is None
        finally:
            await s.close()

    asyncio.run(run())


def test_visible_activation_wait_uses_matching_display_events_and_fresh_ax(monkeypatch):
    async def run():
        s, posted = session_with_wire(monkeypatch, ax=True)
        await foreground(s, "Safari")
        first = frame(s)
        # Parameterize the known destination display without adding a fixture
        # delay: keep the ACK and the existing capture on the same display.
        original = s.request

        async def request(*args, **kwargs):
            response = await original(*args, **kwargs)
            if "observed" in response:
                response["observed"]["display"] = str(DISPLAY)
            return response

        monkeypatch.setattr(s, "request", request)
        try:
            assert (await WireSink(s).execute(parse_line('open_app "Notes"'), first)).error is None
            pending = asyncio.create_task(wait_for_launch_view(s, timeout=0.5))
            await asyncio.sleep(0)  # let the event waiter register
            frame(s, display=DISPLAY + 1)
            await foreground(s, "Notes")
            await asyncio.sleep(0)
            assert not pending.done()
            fresh = frame(s)
            await asyncio.wait_for(pending, 0.2)

            s.last_ax_app, s.ax_windows = "Notes", [[10, 10, 100, 100]]
            s.last_ax_t = first.t
            s.last_ax_display = DISPLAY
            next_cmd = parse_line("press cmd+n")
            assert (await WireSink(s).execute(next_cmd, fresh)).error == LAUNCH_CONTEXT_PENDING
            s.last_ax_t = s.clock.now()
            s.last_ax_display = DISPLAY + 1
            assert (await WireSink(s).execute(next_cmd, fresh)).error == LAUNCH_CONTEXT_PENDING
            s.last_ax_display = DISPLAY
            assert (await WireSink(s).execute(next_cmd, fresh)).error is None
            assert posted == ['open_app "Notes"', "press cmd+n"]
        finally:
            await s.close()

    asyncio.run(run())


def test_visible_activation_still_checks_foreground_after_working_label_yields(monkeypatch):
    async def run():
        s, posted = session_with_wire(monkeypatch)
        await foreground(s, "Safari")
        first = frame(s)
        try:
            assert (await WireSink(s).execute(parse_line('open_app "Notes"'), first)).error is None
            await foreground(s, "Notes")
            fresh = frame(s)
            label = s.label

            async def interrupted(label_value):
                if label_value == "Working":
                    await foreground(s, "Safari")
                await label(label_value)

            monkeypatch.setattr(s, "label", interrupted)
            assert (await WireSink(s).execute(parse_line('type "hello"'), fresh)).error == LAUNCH_CONTEXT_PENDING
            assert posted == ['open_app "Notes"'] and s.launch_context is not None
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(("mode", "visible", "previous_app"), [
    ("drive", "true", "Notes"),  # idempotent activation of the foreground app
    ("drive", None, "Safari"),  # legacy ACK without a window assertion
    ("drive", "true", None),    # legacy client does not supply foreground state
    ("background", "true", "Safari"),  # process-bound input does not depend on foreground
])
def test_ready_background_and_legacy_launches_do_not_gain_a_global_input_lock(monkeypatch, mode, visible, previous_app):
    async def run():
        s, posted = session_with_wire(monkeypatch, mode=mode, visible=visible)
        if previous_app is not None:
            await foreground(s, previous_app)
        first = frame(s)
        try:
            assert (await WireSink(s).execute(parse_line('open_app "Notes"'), first)).error is None
            assert s.launch_context is None
            assert (await WireSink(s).execute(parse_line("press cmd+n"), first)).error is None
            assert posted == ['open_app "Notes"', "press cmd+n"]
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(("ack_app", "mode", "previous_app", "blocked"), [
    ("Safari", "drive", "Notes", True),
    (None, "drive", "Notes", False),  # no actual browser identification in the ACK
    ("Safari", "drive", "Safari", False),
    ("Safari", "background", "Notes", False),
])
def test_visible_url_open_fences_only_a_concrete_browser_foreground_mismatch(
    monkeypatch, ack_app, mode, previous_app, blocked,
):
    async def run():
        s, posted = session_with_wire(monkeypatch, mode=mode)
        original = s.request

        async def request(*args, **kwargs):
            result = await original(*args, **kwargs)
            if "observed" in result:
                result["observed"].pop("app")
                if ack_app is not None:
                    result["observed"]["app"] = ack_app
            return result

        monkeypatch.setattr(s, "request", request)
        await foreground(s, previous_app)
        old_frame = frame(s)
        line = 'open_url "https://example.com" "Safari"'
        next_line = 'type "hello"'
        try:
            assert (await WireSink(s).execute(parse_line(line), old_frame)).error is None
            outcome = await WireSink(s).execute(parse_line(next_line), old_frame)
            assert outcome.error == (LAUNCH_CONTEXT_PENDING if blocked else None)
            if blocked:
                assert posted == [line]
                await foreground(s, ack_app)
                assert (await WireSink(s).execute(parse_line(next_line), frame(s))).error is None
            assert posted == [line, next_line]
        finally:
            await s.close()

    asyncio.run(run())
