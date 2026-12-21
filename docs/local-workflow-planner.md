# Local workflow planner

OpenSkyDiver can run explicit sequences of two to four prebuilt commands. Say “Open Finder, then open Calculator,” or enter the same text in the menu bar. Common steps include opening apps, finding text, opening a tab, using a shortcut, and entering quoted text. These reuse the [command parser](../src/skydrift/commands.py) and [spoken shortcuts](../src/skydrift/fastpath.py).

OpenSkyDiver first compiles the full sequence. If an action is unsupported, it leaves the request to the existing routing path. It advances after each confirmed native execution. A refusal, error, cancellation, or unexpected selection stops the sequence. Exact single-step commands still use the local fast path. The cloud planner remains a separate setting.

## Pilot

The built-in route runs without a model. Pilot is an optional preview for compatible local checkpoints. It checks the next command ID, and the app verifies it against the compiled order. To test a compatible checkpoint on Apple Silicon, run from the checkout root in a Python environment with `mlx-lm` installed. The endpoint binds to loopback and serves command proposals.

```sh
PYTHONPATH=src python scripts/serve-local-planner.py --model /path/to/the/model
curl http://127.0.0.1:18045/health
```

Choose **Settings → Models → Pilot**. Leave the cloud planner **Off** for local-only use, or choose **As backup** for tasks outside the local routes. For a separately managed brain, set `workflow_planner_url = "http://127.0.0.1:18045"` in its config.

Try a reversible sequence on a clean test desktop, such as “Open Finder, then open Calculator.” An explicit shortcut or quoted literal can also be used, such as `Open TextEdit, then press cmd+n, then type "hello"`. The workflow layer supports explicit sequences of known commands. Use Settings → Model Logs to check which route handled a request.
