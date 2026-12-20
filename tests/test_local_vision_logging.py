"""Visual decisions log only metadata, including an honest fallback outcome."""
import asyncio
import json
from io import BytesIO

import pytest
from PIL import Image

from skydrift.decide.base import Answer
from skydrift.live.resolve import NONE_OF_THESE, choose_element
from skydrift.types import Frame


TARGET = "private spoken target"
ELEMENT = {"role": "AXButton", "label": TARGET, "x": 18, "y": 22, "w": 25, "h": 30}
PRIVATE_ENDPOINT = "http://127.0.0.1:8001/private-credential"
PRIVATE_FAILURE = "private provider error"


def frame():
    buf = BytesIO()
    Image.new("RGB", (96, 96)).save(buf, format="JPEG")
    return Frame(buf.getvalue(), 96, 96, 0)


class Vision:
    name = PRIVATE_ENDPOINT
    base_url = PRIVATE_ENDPOINT

    def __init__(self, answer, *, delay=0, failure=None):
        self.answer = answer
        self.delay = delay
        self.failure = failure
        self.calls = 0

    async def decide(self, questions, *, text, images):
        self.calls += 1
        assert questions[0].options == ["marker 1", NONE_OF_THESE]
        assert TARGET in text
        assert len(images) == 1
        if self.delay:
            await asyncio.sleep(self.delay)
        if self.failure:
            raise RuntimeError(PRIVATE_FAILURE)
        return [] if self.answer is None else [self.answer]


def log_to(records):
    def record(kind, **data):
        records.append({"type": kind, **data})
    return record


@pytest.mark.parametrize(("vision", "reason"), [
    (Vision(Answer("target", "choice", choice="marker 1", confidence=.98)), None),
    (Vision(Answer("target", "choice", choice="marker 1", confidence=.5)), "low_confidence"),
    (Vision(Answer("target", "choice", choice="marker 1")), "low_confidence"),
    (Vision(Answer("target", "choice", choice=NONE_OF_THESE)), "no_match"),
    (Vision(None), "no_answer"),
    (Vision(None, delay=1), "timed_out"),
    (Vision(None, failure=True), "unavailable"),
])
def test_screen_target_logs_fixed_codes_not_raw_payloads(vision, reason):
    records = []
    result = asyncio.run(choose_element(vision, TARGET, [ELEMENT], timeout_s=.1, frame=frame(), log=log_to(records)))
    assert vision.calls == 1
    assert result == (ELEMENT if reason is None else None)
    started, finished = records
    assert started["type"] == "model_call_started"
    assert finished["type"] == "model_call"
    assert finished["call_id"] == started["call_id"]
    assert finished["images"] == 1 and finished["location"] == "local"
    assert finished["operation"] == "screen_target"
    assert finished["outcome"] == ("ok" if reason is None else "fallback")
    assert finished.get("reason") == reason
    assert set(finished) <= {"type", "call_id", "model", "operation", "location", "images", "outcome", "ms", "reason"}
    encoded = json.dumps(records)
    assert TARGET not in encoded and PRIVATE_ENDPOINT not in encoded and PRIVATE_FAILURE not in encoded


def test_remote_vision_is_not_reported_as_local():
    vision = Vision(None)
    vision.base_url = "https://model.example/v1"
    records = []
    asyncio.run(choose_element(vision, TARGET, [ELEMENT], timeout_s=.1, frame=frame(), log=log_to(records)))
    assert records[-1]["location"] == "cloud"


def test_skipped_vision_does_not_create_a_model_call():
    vision = Vision(None)
    records = []
    assert asyncio.run(choose_element(vision, TARGET, [ELEMENT] * 13, timeout_s=.1, frame=frame(), log=log_to(records))) is None
    assert not records and vision.calls == 0
