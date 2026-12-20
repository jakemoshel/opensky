# Local MLX servers on Apple Silicon

This profile assumes the pinned snapshots, adapter, timing checkpoint and both virtual environments already exist under `.local-models`. It converts weights in memory on startup. Keep the original files for rollback. Startup temporarily needs more memory than steady inference.

Install `mlx==0.33.0` in both the OpenDive and decider environments. From the repository root, with the original servers listening on 8000 and 8001 and the use-mlx marker absent, run each command in a separate terminal.

```sh
.local-models/decider-venv/bin/python scripts/nano_mlx.py --port 18000
```

```sh
HF_HUB_CACHE="$PWD/.local-models/hub" PYTHONPATH=.local-models/opendive \
.local-models/opendive/.venv/bin/python scripts/serve-kinglet.py --mlx --port 18001 \
  --adapter .local-models/kinglet/results/v3-train/v3a/run/best \
  --timing-gate .local-models/kinglet/runs/rc-v3-bienc-s13/best
```

Run `.local-models/opendive/.venv/bin/python scripts/check_local_models.py`. Review the reported latency and probability changes. The check fails on different choices or timing decisions. Stop both test servers with Control-C.

For the local OpenSkyDiver install, the decider venv must be accessible through `~/.skydrift/decider-venv`. Install the wrapper after any package reinstall. Use the original launcher's single-line Python shebang with a space-free path.

```sh
bin=.local-models/decider-venv/bin
cp -n "$bin/opendecider" "$bin/opendecider-original"
(head -1 "$bin/opendecider-original"; cat scripts/opendecider-local) > "$bin/opendecider.next"
chmod +x "$bin/opendecider.next"
mv "$bin/opendecider.next" "$bin/opendecider"
touch .local-models/use-mlx
```

Remove `.local-models/use-mlx` to restore the original inference paths. Changes take effect when the app and Kinglet launch agent next start. Restart Kinglet with `launchctl kickstart -k gui/$(id -u)/dev.skydrift.kinglet`. Nano reports its device at `http://127.0.0.1:8000/health`.
