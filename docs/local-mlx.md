# Local decisions on Apple Silicon

The optional MLX profile runs two loopback servers. [Nano 8-bit](https://huggingface.co/jakemoshel/opendecider-nano-mlx-8bit) handles text choices. [Kinglet 4-bit](https://huggingface.co/jakemoshel/kinglet-2b-mlx-4bit) handles screenshots and hosts a separate CPU timing gate. The app still uses your selected planner for open-ended requests.

## Install once

Build the app first using the [source instructions](../README.md). You need uv, several gigabytes of free disk space and an internet connection. Review the [Kinglet notice](https://huggingface.co/sahilmahendrakar/Kinglet-2B/blob/main/NOTICE) and [LFM Open License](https://huggingface.co/LiquidAI/d1-2B/blob/main/LICENSE), including commercial limits. Nano uses [Apache 2.0](https://huggingface.co/manjunathshiva/opendecider-nano/blob/main/LICENSE).

```sh
scripts/setup-mlx.sh
```

The script creates separate environments under `.local-models`, fetches pinned snapshots and checks model hashes. When the checkout path contains a colon, run `scripts/install.sh` first: the MLX environments use the same checkout’s private environment directory, with links under `.local-models`. Weight files stay in the checkout. Kinglet needs the original d1-2B vision tower, embeddings and output head. Its pinned Python model code runs locally with `trust_remote_code=True`. The action adapter is already merged into the decoder. Do not apply it twice. The setup leaves login items and your settings alone.

## Start and check

Start before opening the app so the default Nano server does not claim port 8000. In one terminal run the following.

```sh
scripts/run-mlx.sh
```

Wait for both servers to report ready. In another terminal check the two endpoints.

```sh
curl -fsS http://127.0.0.1:8000/health
curl -fsS http://127.0.0.1:8001/health
```

Expect Nano to report device `mlx` and Kinglet to report `timing` as true. If startup fails, check free memory, port conflicts and whether setup completed. Startup uses more memory than steady inference.

## Connect the app

Merge these top-level keys into `~/.config/skydrift/config.toml` before any section headers. Create the parent directory if needed. Preserve other settings and replace existing keys in place.

```toml
vision_decider = "systemone:http://127.0.0.1:8001?images=1"
timing_gate_url = "http://127.0.0.1:8001"
```

Open OpenSkyDrive. In Settings → Safety → Advanced model settings select **OpenDecider nano (local)** at `http://127.0.0.1:8000`. Restart the service if it was already running when you edited the file. Use a visible target and try “Circle the search button.” A direct Accessibility match can bypass model inference. Check Model Logs for the route.

To stop both servers, press Control-C in their terminal. To revert, restore your previous decision model and configuration, then reopen the app. No original weights are overwritten.

## What we measured

On an M4 Mac, both warmed processes used about 3 GiB combined, including the timing model. This excludes the app, planner and speech recognition. Input size, memory pressure and startup affect the result.

| HTTP test | Original median | MLX median | Largest probability shift |
| --- | ---: | ---: | ---: |
| Nano | 33.6 ms | 21.1 ms | 0.47 percentage points |
| Kinglet | 417.5 ms | 394.4 ms | 1.2 percentage points |

The test repeated synthetic app choices and generated screenshots over 24 measured trials per server. All choices and three timing checks agreed. A separate reload test matched the in-memory MLX results exactly on those cases. Results on real desktops may differ. For a comparison with original servers on 8000 and 8001 and candidates on 18000 and 18001, run `.local-models/mlx-king/bin/python scripts/check_local_models.py`.
