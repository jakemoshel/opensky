"""The app gets command lines, and its unquote() does not decode \\uXXXX: text must stay as written."""
import asyncio

import pytest

from skydrift.commands import format_command, parse_line
from skydrift.config import Config
from skydrift.server import session

TEXT = "meet me at the café — “now” 🎉"
TYPED = 'meet me at the café — "now" 🎉'  # both parsers straighten curly quotes


@pytest.mark.parametrize("utterance", [
    {"text": f"type {TEXT}", "app_name": "Notes", "explicit": True},
    {"text": TEXT, "app_name": "Claude", "ax_snapshot": {"elements": [{"role": "AXTextArea", "label": "Prompt"}]}},
])
def test_dictation_sends_text_as_written(monkeypatch, utterance):
    async def go():
        s = session.Session(Config(decider="local"))
        sent = []

        async def step(commands, *_args, **_kwargs):
            sent.extend(commands)
            return [c.raw + " (ok)" for c in commands]

        def no_planner(*_args, **_kwargs):
            raise AssertionError("dictation must not start a planner")

        monkeypatch.setattr(s, "_run_direct_commands", step)
        monkeypatch.setattr(s, "start", no_planner)
        try:
            await s._process_utterance({"focused_is_text": True, "focused_role": "AXTextArea", **utterance}, s.generation)
        finally:
            await s.close()
        return sent

    [cmd] = asyncio.run(go())
    assert cmd.args["text"] == TEXT and "\\u" not in cmd.raw
    assert parse_line(cmd.raw).args["text"] == TYPED


@pytest.mark.parametrize("line", ['label 10 20 "café 🎉"', 'box 10 20 30 40 "café 🎉"'])
def test_rewritten_drawing_text_stays_as_written(line):
    assert format_command(parse_line(line)) == line
