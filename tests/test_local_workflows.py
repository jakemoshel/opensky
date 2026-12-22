import asyncio

import pytest

from skydrift.config import Config
from skydrift.server import session
from skydrift.server.planner_policy import PlannerBlocked, PlannerPolicy
from skydrift.types import Frame


@pytest.mark.parametrize("explicit", [True, False])
@pytest.mark.parametrize("ready", [True, False])
@pytest.mark.parametrize("snapshot", [True, False, "interrupted"])
def test_multi_step_app_request_never_executes_a_local_first_step(monkeypatch, explicit, ready, snapshot):
    async def run():
        spec = "codex:fixture"
        policy = PlannerPolicy(spec if ready else "")
        policy.verified_spec = spec if ready else ""
        s = session.Session(Config(provider=spec, decider="local"), planner_policy=policy)
        s.mode = "drive"
        s.modes.add("drive")
        s.consent = True
        calls = []
        review_requests = []

        if snapshot:
            s.capabilities.add("review_snapshot")

        async def emit(kind, **data):
            if kind == "capture.review":
                review_requests.append(data)
            return True

        monkeypatch.setattr(s, "emit", emit)
        review_started = asyncio.Event()
        release_review = asyncio.Event()

        class Provider:
            name = spec
            supports_images = True

            async def stream(self, messages, *, images, max_tokens):
                calls.append((messages, images))
                if messages[0].content.startswith("Review the final screenshot"):
                    if not review_started.is_set():
                        review_started.set()
                        await release_review.wait()
                        yield "contradicted"
                    else:
                        yield "confirmed"
                else:
                    yield 'done "Fixture complete"\n'

        def local_action(*_args, **_kwargs):
            raise AssertionError("No local workflow may execute.")

        monkeypatch.setattr(s, "_run_direct_commands", local_action)
        monkeypatch.setattr(session, "get_provider", lambda *_: Provider())
        frame = Frame(b"fixture", 80, 60, s.clock.now(), meta={"display": 1})
        s.ring.push(frame)
        original_wait = s.ring.wait_for
        snapshot_waiting = asyncio.Event()

        async def fresh_frame(predicate, timeout):
            if timeout == 3:
                if snapshot == "interrupted" and len(review_requests) == 1:
                    snapshot_waiting.set()
                    await asyncio.Future()
                seq = s.ring.newest().seq + 1
                meta = {"display": 1}
                if snapshot:
                    review = review_requests[-1]
                    assert review["display"] == "1"
                    meta["review_id"] = review["review_id"]
                    assert not predicate(Frame(b"feed", 80, 60, s.clock.now(), seq=seq, meta={"display": 1}))
                    assert not predicate(Frame(b"wrong display", 80, 60, s.clock.now(), seq=seq,
                                               meta={**meta, "display": 2}))
                s.ring.push(Frame(b"final fixture", 80, 60, s.clock.now(), seq=seq, meta=meta))
            return await original_wait(predicate, timeout)

        monkeypatch.setattr(s.ring, "wait_for", fresh_frame)
        request = "open Notes then press cmd+s"
        data = {"text": request, "app_name": "Fixture", "explicit": explicit, "addressed": True}
        try:
            if ready:
                await s._process_utterance(data, s.generation)
                if snapshot == "interrupted":
                    await asyncio.wait_for(snapshot_waiting.wait(), timeout=1)
                    first_job = s.job
                    next_request = {**data, "text": "open Calendar then press cmd+n"}
                    await asyncio.wait_for(s._process_utterance(next_request, s.generation), timeout=1)
                    assert first_job.done()
                    first = s.tasks.list()[0]
                    assert first.status == "done"
                    assert s.tasks.notes(first.id)[-1] == "Could not verify the result."
                    assert len(s.tasks.list()) == 2
                    return
                await asyncio.wait_for(s.job, timeout=1)
                await asyncio.wait_for(review_started.wait(), timeout=1)
                first = s.tasks.list()[0]
                assert first.status == "done"
                assert s.status == "Listening"
                assert s.tasks.notes(first.id)[-1] == "Checking result in background."
                assert len(calls) == 2
                assert request in calls[0][0][-1].content
                assert calls[0][1] == [frame]
                assert len(calls[1][1]) == 1
                assert calls[1][1][0] is not frame
                assert calls[1][1][0].t > frame.t
                assert "Review the final screenshot" in calls[1][0][0].content
                await s._barge_in({"deliberate": explicit})
                assert s._completion_reviews
                second_frame = Frame(b"next request", 80, 60, s.clock.now(), seq=3, meta={"display": 1})
                s.ring.push(second_frame)
                second = {**data, "text": "open Calendar then press cmd+n"}
                s._enqueue_utterance(second, explicit=explicit)
                async with asyncio.timeout(1):
                    while len(calls) < 4 or s._task_running():
                        await asyncio.sleep(0)
                assert not release_review.is_set()
                assert second["text"] in calls[2][0][-1].content
                assert calls[2][1] == [second_frame]
                assert len(calls[3][1]) == 1 and calls[3][1][0].seq == 4
                release_review.set()
                await asyncio.gather(*s._completion_reviews)
                second_task = s.tasks.list()[1]
                assert s.tasks.notes(first.id)[-1].startswith("Needs attention")
                assert s.tasks.notes(second_task.id)[-1] == "Result verified."
                assert s.status == "Listening"
            else:
                with pytest.raises(PlannerBlocked, match="Finish cloud planner setup"):
                    await s._process_utterance(data, s.generation)
                assert not calls
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("spec", ["none:", "fake:demo", "ollama:model", "codex:fixture"])
def test_required_cloud_refuses_unverified_providers(spec):
    policy = PlannerPolicy(spec)
    with pytest.raises(PlannerBlocked):
        policy.require(Config(provider=spec))


def test_required_cloud_rejects_overrides_and_nonstandard_endpoint(monkeypatch):
    spec = "openai:fixture"
    monkeypatch.setenv("OPENAI_API_KEY", "mock")
    cfg = Config(provider=spec)
    policy = PlannerPolicy(spec)
    policy.verified_spec = spec
    with pytest.raises(PlannerBlocked, match="change"):
        policy.require(cfg, "codex:fixture")
    monkeypatch.setenv("SKYDRIFT_OPENAI_BASE_URL", "http://localhost:8123")
    with pytest.raises(PlannerBlocked, match="endpoint"):
        policy.require(cfg)


def test_literal_say_routes_to_dictation_only_in_focused_field():
    from skydrift.router import route_utterance

    async def run():
        for app in ("Notes", "Claude"):
            decision = await route_utterance("say hello there", focused_is_text=True, app_name=app)
            assert (decision.mode, decision.text) == ("dictate", "hello there")
        decision = await route_utterance("say hello there", focused_is_text=False, app_name="Notes", explicit=True)
        assert decision.mode != "dictate"
        decision = await route_utterance("say hello and press enter", focused_is_text=True, app_name="Notes")
        assert (decision.mode, decision.text) == ("dictate", "hello and press enter")
        decision = await route_utterance("Say I can do Friday but ask what time", focused_is_text=True, app_name="Claude")
        assert (decision.mode, decision.text) == ("dictate", "I can do Friday but ask what time")

    asyncio.run(run())


@pytest.mark.parametrize("approved", [True, False, None])
@pytest.mark.parametrize("guarded", [True, False])
def test_literal_say_uses_no_planner_and_gates_return(monkeypatch, approved, guarded):
    async def run():
        s = session.Session(Config(provider="none", decider="local"), planner_policy=PlannerPolicy(""))
        s.mode = "drive" if guarded else "dry-run"
        if guarded:
            s.capabilities = {"guarded_draft"}
        dispatched = []
        draft = []

        async def step(commands, generation, **kwargs):
            dispatched.extend(commands)
            draft.append(kwargs.get("draft_id"))
            return [command.raw + " (ok)" for command in commands]

        def no_planner(*args, **kwargs):
            raise AssertionError("literal say must not start a planner")

        async def confirm(_key, kind, _timeout, **kwargs):
            assert kind == "confirm.request" and kwargs["summary"] == "Should I send it?"
            assert kwargs["manual_required"] is True
            return approved

        monkeypatch.setattr(s, "request", confirm)
        monkeypatch.setattr(s, "_run_direct_commands", step)
        monkeypatch.setattr(s, "start", no_planner)
        try:
            await s._process_utterance({"text": "say hello there", "focused_is_text": True,
                                        "app_name": "Claude", "app_pid": 42, "explicit": True}, s.generation)
            assert dispatched[0].verb == "type" and dispatched[0].args["text"] == "hello there"
            if guarded:
                assert draft[0]
            if guarded and approved is True:
                assert [c.verb for c in dispatched] == ["type", "press"]
                assert dispatched[1].args["keys"] == ["return"] and draft[0] == draft[1]
            else:
                assert len(dispatched) == 1
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("operation", ["plan", "completion_review"])
@pytest.mark.parametrize("block", ["preview", "revoked", "stopped", "cropped", "targeted", "missing_frame", "secure"])
def test_provider_io_rechecks_cloud_policy(monkeypatch, block, operation):
    async def run():
        spec = "codex:fixture"
        policy = PlannerPolicy(spec)
        policy.verified_spec = spec
        s = session.Session(Config(provider=spec, decider="local"), planner_policy=policy)
        if block == "targeted":
            s.target_app = "Fixture"

        class Provider:
            name = spec

            async def stream(self, *_args, **_kwargs):
                pytest.fail("A blocked request reached provider I/O")
                yield ""

        async def focus():
            return {"role": "AXSecureTextField"} if block == "secure" else {}

        monkeypatch.setattr(session, "get_provider", lambda *_: Provider())
        monkeypatch.setattr(s, "focused_field", focus)
        try:
            brain = s.brain(planning=True)
            meta = {"region": [0, 0, 80, 60], "windows": 1} if block == "cropped" else {}
            frame = Frame(b"fixture", 80, 60, s.clock.now(), meta=meta)
            s.ring.push(frame)
            if block == "revoked":
                policy.consent = ""
            if block == "stopped":
                s.generation += 1
            with pytest.raises(PlannerBlocked):
                async for _ in brain.provider_stream(
                    [], [] if block == "missing_frame" else [frame], "speech_preview" if block == "preview" else operation,
                ):
                    pytest.fail("A blocked request produced output")
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("authorized", [True, False])
def test_explicit_verification_sends_only_synthetic_data(monkeypatch, authorized):
    async def run():
        spec = "openai:fixture"
        policy = PlannerPolicy(spec if authorized else "")
        s = session.Session(Config(provider=spec, decider="local"), planner_policy=policy)
        sent = []
        monkeypatch.setenv("OPENAI_API_KEY", "mock")

        class Provider:
            base_url = "https://api.openai.com/v1"

            async def stream(self, messages, *, images, max_tokens):
                sent.append((messages, images))
                yield "red"

        monkeypatch.setattr(session, "get_provider", lambda *_: Provider())
        s.ring.push(Frame(b"private fixture", 80, 60, s.clock.now()))

        try:
            await s._verify_planner()
            assert len(sent) == int(authorized)
            if authorized:
                messages, images = sent[0]
                assert len(messages) == len(images) == 1
                assert (images[0].width, images[0].height) == (64, 64)
                assert images[0].jpeg.startswith(b"\xff\xd8")
                assert policy.status(s.cfg) == "ready"
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(("utterance", "local_verb"), [
    ("open Calculator", "open_app"),
    ("click Preferences", None),
    ("circle Preferences", None),
])
def test_app_routes_builtin_actions_locally_and_unresolved_targets_to_cloud(monkeypatch, utterance, local_verb):
    async def run():
        s = session.Session(Config(decider="local"), planner_policy=PlannerPolicy(""))
        s.ring.push(Frame(b"fixture", 80, 60, s.clock.now()))
        routed = []

        async def direct(commands, *_args, **_kwargs):
            routed.extend(command.verb for command in commands)

        async def plan(text, **_kwargs):
            routed.append(text)

        async def on_display():
            return True

        def no_local_model(*_args):
            pytest.fail("An unresolved target must go directly to the cloud planner")

        monkeypatch.setattr(s, "_run_direct_commands", direct)
        monkeypatch.setattr(s, "start", plan)
        monkeypatch.setattr(s, "on_display", on_display)
        monkeypatch.setattr(s, "_tier1_ax_choose", no_local_model)
        monkeypatch.setattr(s, "ax_decider", no_local_model)
        monkeypatch.setattr(s, "vision_decider", no_local_model)
        try:
            await s._process_utterance(
                {"text": utterance, "addressed": True, "app_name": "Fixture",
                 "ax_snapshot": {"elements": []}},
                s.generation,
            )
            assert routed == [local_verb or utterance]
        finally:
            await s.close()

    asyncio.run(run())
