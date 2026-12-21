# Local workflow planner

OpenSkyDiver can run explicit sequences of two to four prebuilt commands. Say “Open Finder, then open Calculator,” or enter the same text in the menu bar. Common steps include opening apps, finding text, opening a tab, using a shortcut, and entering quoted text. These reuse the [command parser](../src/skydrift/commands.py) and [spoken shortcuts](../src/skydrift/fastpath.py).

OpenSkyDiver first compiles the full sequence. If an action is unsupported, it leaves the request to the existing routing path. It advances after each confirmed native execution. A refusal, error, cancellation, or unexpected selection stops the sequence. Exact single-step commands still use the local fast path. The cloud planner remains a separate setting.

## Pilot

The built-in route runs without a model. If Pilot cannot be reached before the first step, the compiled workflow can still run in order. Pilot is enabled by default for an app-managed brain, but needs a separately started compatible local server. It checks the next command ID, and the app verifies it against the compiled order. Pilot receives the frontmost app and bounded, fresh accessibility labels when available; it is text-only and does not receive the screenshot. Settings reports connected configuration separately from local server response. To test a compatible checkpoint on Apple Silicon, run from the checkout root in a Python environment with `mlx-lm` installed. The endpoint binds to loopback and serves command proposals.

```sh
PYTHONPATH=src python scripts/serve-local-planner.py --model /path/to/the/model
curl http://127.0.0.1:18045/health
```

Choose **Settings → Models → Pilot**. Leave the cloud planner **Off** for local-only use, or choose **As backup** for tasks outside the local routes. For a separately managed brain, set `workflow_planner_url = "http://127.0.0.1:18045"` in its config.

Try a reversible sequence on a clean test desktop, such as “Open Finder, then open Calculator.” An explicit shortcut or quoted literal can also be used, such as `Open TextEdit, then press cmd+n, then type "hello"`. The workflow layer supports explicit sequences of known commands. Use Settings → Model Logs to check which route handled a request.

A literal “say hello there” in a focused text field enters those words through the local dictation path. It does not generate a draft. After typing, OpenSkyDiver asks “Should I send it?” If you approve, it asks you to send manually because it cannot yet verify that the same field is still focused. Declining leaves the draft in place.
