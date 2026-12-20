"""OpenSkyDrive's spoken name must not turn native shortcuts into planner requests."""
import asyncio

import pytest

from skydrift.decide.fake import FakeDecider
from skydrift.fastpath import FastPath, strip_utterance
from skydrift.router import WAKE_RE, is_addressed_to_agent, route_utterance


@pytest.mark.parametrize(("text", "command"), [
    ("Hey OpenSkyDrive, open Calendar", 'open_app "Calendar"'),
    ("Hey Open Sky Drive, go back", "press cmd+["),
    ("Hey, OpenSkyDrive open a new tab", "press cmd+t"),
    ("Open Sky Drive, open Calendar", 'open_app "Calendar"'),
    ("OpenSkyDrive: go back", "press cmd+["),
    ("Open Sky Drive open Calendar", 'open_app "Calendar"'),
    ("OpenSkyDrive go back", "press cmd+["),
    ("Hey Skydrift, open Calendar", 'open_app "Calendar"'),
    ("Hey Skydive, go back", "press cmd+["),
    ("Hey Mac, go back", "press cmd+["),
])
def test_addressed_shortcuts_stay_native(text, command):
    fastpath = FastPath()
    decider = FakeDecider({"addressed_to_agent": 0.1})
    decision = asyncio.run(route_utterance(
        text, app_name="Safari", focused_is_text=True, decider=decider, fastpath=fastpath,
    ))
    assert decision.mode == "shortcut" and decision.reason == "tier0_shortcut"
    result = fastpath.match(text, app="Safari")
    assert result is not None and [action.raw for action in result.commands] == [command]
    assert not decider.calls


@pytest.mark.parametrize("text", [
    "Hey OpenSkyDrive, the other one",
    "Hey Open Sky Drive the other one",
    "OpenSkyDrive, the other one",
])
def test_new_names_explicitly_address_a_running_agent(text):
    decider = FakeDecider({"addressed_to_agent": 0.0})
    assert asyncio.run(is_addressed_to_agent(text, decider=decider, task_running=True))
    assert not decider.calls


@pytest.mark.parametrize("text", [
    "OpenSkyDrive is fast",
    "Open Sky Drive may be running",
    "Hey OpenSkyDriver, open Calendar",
    "Hey Open Sky Driver, go back",
    "Skydrifted a few years ago",
    "open Sky Drive",
])
def test_brand_mentions_prefixes_and_app_names_are_not_wake_addresses(text):
    assert WAKE_RE.search(text) is None
    assert strip_utterance(text) == text


def test_new_wake_name_does_not_bypass_negation():
    fastpath = FastPath()
    assert fastpath.match("Hey OpenSkyDrive, don't open Calendar", app="Safari") is None
