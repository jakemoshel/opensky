import array
import asyncio
import json
import math
from types import SimpleNamespace

import pytest

from skydrift.audio import EnergyVAD, FakeSTT, VoicePipeline, read_wav, write_wav
from skydrift.audio.sources import resample, wav_chunks
from skydrift.cli import _voice_start, build_parser, main
from skydrift.config import Config
from skydrift.decide.fake import FakeDecider

RATE = 16000


def tone(seconds, amp=8000, freq=220):
    n = int(RATE * seconds)
    return array.array("h", (int(amp * math.sin(2 * math.pi * freq * i / RATE)) for i in range(n))).tobytes()


def silence(seconds):
    return b"\x00\x00" * int(RATE * seconds)


def test_vad_finds_one_utterance():
    vad = EnergyVAD(rate=RATE)
    pcm = silence(0.5) + tone(1.0) + silence(1.0)
    events = []
    step = RATE * 30 // 1000 * 2
    for i in range(0, len(pcm), step):
        events += vad.feed(pcm[i : i + step])
    kinds = [e.kind for e in events if e.kind != "speech"]
    assert kinds == ["start", "end"]
    end = [e for e in events if e.kind == "end"][0]
    assert 0.9 < len(end.pcm) / 2 / RATE < 2.0


def test_rms_dbfs_fast_and_fallback_match(monkeypatch):
    import skydrift.audio.vad as vad_mod

    for empty in (b"", b"\x00", silence(0.02)):
        assert vad_mod.rms_dbfs(empty) == -120.0

    samples = [tone(0.02, amp=8000), tone(0.02, amp=32000), tone(0.02, amp=8000) + b"\x7f"]
    fast_vals = [vad_mod.rms_dbfs(s) for s in samples]
    monkeypatch.setattr(vad_mod, "_audioop", None)
    fallback_vals = [vad_mod.rms_dbfs(s) for s in samples]
    assert vad_mod.rms_dbfs(b"") == -120.0
    assert vad_mod.rms_dbfs(silence(0.02)) == -120.0
    for fast, fb in zip(fast_vals, fallback_vals):
        assert abs(fast - fb) < 0.05


def test_vad_lazy_speech_pcm_avoids_quadratic_copies():
    vad = EnergyVAD(rate=RATE)
    pcm = silence(0.2) + tone(1.0) + silence(0.7)
    step = RATE * 20 // 1000 * 2
    events = []
    for i in range(0, len(pcm), step):
        events += vad.feed(pcm[i : i + step])
    speech = [e for e in events if e.kind == "speech"]
    end = [e for e in events if e.kind == "end"][0]
    assert len(speech) > 10
    # Intermediate speech events remain lazy (unmaterialized) until .pcm is accessed.
    assert speech[0]._pcm is None
    assert speech[len(speech) // 2]._pcm is None
    # Accessing .pcm later still returns exact growing prefixes of the final utterance.
    first_pcm = speech[0].pcm
    mid_pcm = speech[len(speech) // 2].pcm
    assert 0 < len(first_pcm) < len(mid_pcm) < len(end.pcm)
    assert end.pcm.startswith(first_pcm)
    assert end.pcm.startswith(mid_pcm)
    assert speech[-1].pcm == end.pcm


def test_wav_roundtrip_and_resample(tmp_path):
    path = tmp_path / "a.wav"
    write_wav(path, tone(0.2), RATE)
    pcm, rate = read_wav(path)
    assert rate == RATE and len(pcm) == len(tone(0.2))
    assert abs(len(resample(pcm, RATE, 24000)) / 2 - 0.2 * 24000) <= 2


def test_voice_pipeline_acts_before_utterance_ends(tmp_path):
    path = tmp_path / "speech.wav"
    write_wav(path, silence(0.3) + tone(2.5) + silence(0.8), RATE)
    intents, finals = [], []
    pipe = VoicePipeline(
        FakeSTT("search for jev in the browser please"),
        FakeDecider({"addressed_to_agent": 0.95, "intent_complete": 0.9}),
        partial_every_s=0.3,
        on_intent=intents.append,
        on_final=finals.append,
    )
    events = asyncio.run(pipe.run(wav_chunks(path, realtime=True, chunk_ms=30)))
    intent = [e for e in events if e.kind == "intent"]
    final = [e for e in events if e.kind == "final"]
    assert intent and final
    assert intent[0].t < final[0].t  # started acting before the final transcript
    assert intents[0] != finals[0]  # the intent came from a partial
    assert finals == ["search for jev in the browser please"]


def test_voice_pipeline_ignores_background_talk(tmp_path):
    path = tmp_path / "talk.wav"
    write_wav(path, tone(0.8) + silence(0.8), RATE)
    intents = []
    pipe = VoicePipeline(FakeSTT("yeah see you tomorrow"), FakeDecider({"addressed_to_agent": 0.1}), on_intent=intents.append)
    events = asyncio.run(pipe.run(wav_chunks(path, realtime=False)))
    assert intents == [] and [e.kind for e in events][-1] == "ignored"


def test_cli_parser_and_replay(tmp_path, capsys):
    args = build_parser().parse_args(["run", "--text", "x", "--provider", "fake:s"])
    assert args.live is False and args.text == "x"
    run = tmp_path / "r.jsonl"
    lines = [
        {"t": 0, "type": "session", "provider": "fake:s", "decider": "local", "live": False},
        {"t": 0.1, "type": "turn", "turn": 1, "frame_seq": 1},
        {"t": 0.5, "type": "turn_done", "turn": 1, "text": "click 1 1\n"},
        {"t": 0.6, "type": "timing", "turn": 1, "index": 1, "command": "click 1 1", "frame_t": 0.0,
         "request_t": 0.1, "headers_t": 0.2, "line_start_t": 0.3, "line_done_t": 0.35, "dispatched_t": 0.4,
         "app_response_t": None, "feedback_t": None, "extra": {}},
        {"t": 0.7, "type": "run_done", "status": "done", "summary": "ok"},
    ]
    run.write_text("\n".join(json.dumps(x) for x in lines) + "\n")
    assert main(["replay", str(run)]) == 0
    out = capsys.readouterr().out
    assert "click 1 1" in out and "done: ok" in out and "400" in out


def test_voice_start_reports_a_failed_audio_source(tmp_path):
    args = SimpleNamespace(voice_file=str(tmp_path / "missing.wav"))

    async def go():
        brain = SimpleNamespace(add_utterance=lambda text: None)
        await asyncio.wait_for(_voice_start(args, Config(stt="fake:hello"), FakeDecider({}), brain, lambda line: None), 5)

    with pytest.raises(FileNotFoundError):
        asyncio.run(go())


def test_run_with_a_missing_voice_file_exits_with_a_message(tmp_path, monkeypatch, capsys):
    from skydrift.capture import backends, displays

    class Screen:
        name = "fixture"

        def grab(self, *_args, **_kwargs):
            raise RuntimeError("no screen in tests")

    monkeypatch.chdir(tmp_path)
    monkeypatch.setenv("SKYDRIFT_STT", "fake:hello")
    monkeypatch.setenv("SKYDRIFT_DATA_DIR", str(tmp_path))
    monkeypatch.setattr(backends, "make_backend", lambda *_: Screen())
    monkeypatch.setattr(displays, "pick_display", lambda *_: SimpleNamespace(display_id=1, width_pt=10, height_pt=10, scale=1))
    args = ["run", "--voice-file", "missing.wav", "--no-tap", "--provider", "fake:scripted", "--decider", "local"]
    assert main(args) == 2
    assert "voice unavailable: FileNotFoundError" in capsys.readouterr().out
