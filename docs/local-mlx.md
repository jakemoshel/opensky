# OpenDecider Nano with MLX on Apple Silicon

Run `scripts/setup-mlx.sh` to install the pinned Nano snapshot and the MLX environment. Then run `scripts/run-mlx.sh` to start Nano on port 8000. The server runs in that terminal until you press Control-C.

Use `ax_decider = "systemone:http://127.0.0.1:8000"` in `~/.config/skydrift/config.toml` to use Nano for Accessibility target selection. Start the [optional speech timing server](decision-models.md#local-speech-and-timing) separately.
