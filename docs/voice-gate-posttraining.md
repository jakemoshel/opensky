# Post-train the OpenDive speech timing gate

## Goal

Start preparing single-target navigation as soon as a stable partial supplies an actionable target after “open” or “go to.” Use the existing local timing gate. Keep the app responsive when a phrase is incomplete or changes. This is the specification for a separate training run.

## Baseline

Use the checkpoint selected by `scripts/run-local-ai.sh`. OpenSkyDiver displays this checkpoint as the Local Gate Model. Record the checkpoint revision and actual parameter count before training. Verify the upstream schema and training commands in the pinned OpenDive checkout under `.local-models/opendive`, starting with `fastcu/train/biencoder.py` and `fastcu/train/calibrate.py`.

Replay timestamped stable partials through `Session._gate_speech` and `Session._timing_ready` in `src/skydrift/server/session.py`. The loopback `POST /v1/timing` endpoint in `scripts/serve-kinglet.py` takes `text`, `candidates`, and `app` and returns a readiness boolean. Time from the first stable, unique target to the readiness decision, first plan token, and dispatched action. Record cold and warm results separately.

## Training and evaluation data

- Label each stable partial `wait` or `ready`, with the intended resolved target and first correct-ready timestamp. Include earlier prefixes from the same utterance as negatives.
- Cover app names, bookmarks, explicit domains and visible controls. Include speech repairs, app names with shared prefixes, multiword titles and URLs, filler, dictation, negation, quoted commands, background conversation, chained commands, stale UI context, and ASR revisions.
- For example, “open” and “open Google” wait when “Google Calendar” and “Google Drive” both match. “Open Google Calendar” is ready when that target is unique. “Open Google Calendar, actually Drive” can be used to measure cancellation and premature dispatch.
- Generate synthetic or consented examples. Split by speaker, application, target family, and phrase template before generating partial windows. Keep raw transcripts and model weights out of Git. Preserve a held-out set from existing annotation and other command categories.

## Integration

- Start reversible work such as gathering Accessibility context, resolving the target, or starting a cancellable plan while the user finishes speaking. Send one command once a stable target is uniquely resolved and the existing safety checks permit it.
- Reuse the current generation and utterance checks, task cancellation, confirmation, and final-transcript deduplication. Invalidate prepared work if the stable prefix, frontmost app, or relevant frame changes. Keep mutating, ambiguous, and compound actions subject to the existing confirmation rules.
- Keep the existing checkpoint as a rollback. A missing or timed-out timing model should continue to wait for final speech. Run offline unit and replay tests with fake executors and synthetic frames.

## Acceptance and handoff

Report baseline versus candidate on held-out data. Include median and p95 time to correct readiness and dispatch, the fraction of eligible requests ready before final speech, and premature-ready, wrong-target, duplicate-action, and missed-ready rates. Publish counts and timings for each hard negative category. Require zero wrong-target or duplicate dispatches in replay and no annotation regression. Pick and report the earliest threshold that meets these constraints. Return the checkpoint path, training command, data manifest, metrics, threshold, and rollback steps for Jake to review before activation.
