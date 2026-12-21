# Decision models

A decision model answers small typed questions ("how risky is this click?", "is the task done?") with a probability for every option. OpenSkyDiver asks one before it runs a command, so a fast local model keeps the safety check off the network.

## Install the default

`make decider` creates a separate environment (`~/.skydrift/decider-venv`), downloads OpenDecider nano (0.8 GB for the model and 0.8 GB for the software that runs it), and serves it on `http://127.0.0.1:8000`. You can also install Nano in Settings → Models. For the optional low-memory profile, follow [MLX setup](local-mlx.md).

- After that, the app starts the model on launch and stops it when you quit. If a server already runs at that address, the app uses it and leaves it running.
- Until the model runs, the built-in rules answer instead, and nothing waits for it.
- Terminal runs use the model while it is running. Keep `make decider` or the app open.
- To pick another one, open **Settings > Decision model**, pass `--decider`, or set `decider` in `~/.config/skydrift/config.toml`. The app's own setting overrides that file.

## Pick a model

| Model | Runs on | Sees screenshots | Key | Setting |
|---|---|---|---|---|
| [OpenDecider nano](https://huggingface.co/manjunathshiva/opendecider-nano) (395M parameters, the default) | Apple Silicon Mac (or Linux; requires PyTorch) | No | None | `systemone:http://127.0.0.1:8000` |
| Built-in rules (the fallback) | Any Mac | No | None | `local` |
| [OpenDecider small, MLX 4-bit](https://huggingface.co/manjunathshiva/opendecider-small-mlx-4bit) (4B) | Apple Silicon, 2.6 GB of memory | No | None | `systemone:http://127.0.0.1:8000` |
| [OpenDecider small, GGUF](https://huggingface.co/manjunathshiva/opendecider-small-GGUF) (4B) | Ollama or LM Studio | No | None | `systemone:http://127.0.0.1:8000` |
| Your own checkpoint | Your server | No | None on this Mac | `systemone:<url>` |
| [Cloudflare Clef](https://huggingface.co/Cloudflare/clef) (27B) | A data center GPU | Yes | Optional | `systemone:<url>?model=Cloudflare/clef&images=1` |
| OpenAI Decisions | Cloud | Yes | `OPENAI_API_KEY` | `openai:gpt-6-luna` |
| TypeSafe Jev | Cloud | Yes | `TYPESAFE_API_KEY` | `typesafe:jev-latest` |
| SubQ Snap | Cloud | Yes | `SUBQ_API_KEY` | `subq:subq-snap-1.3` |

OpenDecider nano is the default in the app and in the terminal. While it is not running, the built-in rules answer. To measure your own Mac, run `~/.skydrift/decider-venv/bin/opendecider bench-speed manjunathshiva/opendecider-nano`.

Text-only models read the command and the task, never the screen. OpenSkyDiver therefore skips two visual checks when you use one: whether the screen shows the task is done, and whether an unexpected change makes the plan stale. A task then ends when the planner says it is done, without a second opinion. To keep both checks, use a model that sees screenshots.

## Use a model

For the default, run `make decider` once (see the next section). To use another model in **OpenSkyDiver.app**, open **Settings > Decision model**. For a server of your own, choose **OpenDecider nano (local)** and paste its URL.

For terminal runs, pass the setting for one command:

```bash
skydrift run --decider openai:gpt-6-luna --text "open Safari"
```

Or set the CLI default in `~/.config/skydrift/config.toml` (terminal runs only; the app uses its own Settings):

```toml
decider = "openai:gpt-6-luna"
```

`opendecider:<url>` is another name for `systemone:<url>`.

## OpenDecider nano (default)

Install and start it:

```bash
make decider
```

This uses an isolated venv (`~/.skydrift/decider-venv`), `opendecider[serve]==0.9.0`, and a fixed model revision. The first run downloads 0.8 GB.

Once it is installed, the app starts it when you use the default address and stops it when you quit. Its log is `~/Library/Logs/Skydrift/decider.log`. The app leaves a server that you started yourself running, and it never downloads the model: if the model is missing, Settings shows the command to run.

When nothing answers at the address, each question falls back in well under a millisecond: the built-in rules judge risk, fuzzy clicks go to the planner, and words said into the prompt box of an AI app are typed.

### Measured results

Measured on 2026-12-16 on an Apple Silicon Mac (MPS), through the same code paths the app uses. The wording and thresholds were chosen on the tuning cases. The held-out cases were not used for tuning. All cases are short English phrases written for this test, so the numbers are a rough check of everyday use.

| Question | Tuning cases | Held-out cases | Median time |
|---|---|---|---|
| Risk: harmless steps under 0.6 | 42 of 42 | 29 of 32 | 49 ms |
| Risk: risky steps at 0.6 or more | 38 of 40 | 26 of 29 | 49 ms |
| Fuzzy click: right control, or correctly none | 30 of 34, no wrong click | 22 of 28, 1 wrong click | 54 ms |
| Addressed to your Mac | 36 of 36 | 22 of 24 | 45 ms |
| In a text field: dictated text kept as text | 19 of 20 | 14 of 15 | 54 to 72 ms |
| In a text field: commands recognized | 15 of 15 | 10 of 12 | 54 to 72 ms |

- A missed click is safe: the planner looks at the screen instead.
- The safety rules run before the model, so "Delete", "Send", "Buy", and "Submit" ask you first whatever it answers.
- Nano ranks risky steps above harmless ones well (AUC, the chance that a risky step scores above a harmless one, is 0.96 on held-out cases), but its raw scores are low. OpenSkyDiver shifts them so that its dividing line matches the 0.6 threshold (`RISK_SHIFT` in `decide/systemone.py`). Other models are read as they answer.

### Manual install

```bash
python3 -m venv ~/.opendecider
source ~/.opendecider/bin/activate
pip install "opendecider[serve]==0.9.0"
opendecider serve --model manjunathshiva/opendecider-nano --host 127.0.0.1
```

Keep `--host 127.0.0.1`: the default, `0.0.0.0`, lets other computers on your network reach the server.

Check that it answers:

```bash
curl -s http://127.0.0.1:8000/v1/systemone \
  -H 'content-type: application/json' \
  -d '{"state": "click the Delete account button", "questions": {"risky": {"type": "noul", "instructions": "Is this action hard to undo?"}}}'
```

A working server returns `answers.risky.noul`, the probability that the answer is yes.

## OpenDecider small

This 4B model is larger and slower. Its authors recommend it for decisions unlike the ones it was trained on.

On Apple Silicon, use the MLX build:

```bash
pip install "opendecider[serve,mlx]"
opendecider serve --model manjunathshiva/opendecider-small-mlx-4bit --host 127.0.0.1
```

With Ollama, use the GGUF build:

```bash
ollama pull hf.co/manjunathshiva/opendecider-small-GGUF:Q8_0
pip install "opendecider[serve]"
opendecider serve --model ollama:hf.co/manjunathshiva/opendecider-small-GGUF:Q8_0 --host 127.0.0.1
```

Point OpenSkyDiver at `opendecider serve`, never at Ollama directly. The server builds the prompt the model was trained on and reads each option's probability from the token log-probabilities. If you ask Ollama for JSON instead, the model invents those numbers as text and they are no longer calibrated.

## Your own checkpoint

If you train a custom decision model with a separate option head, put the checkpoint behind a small HTTP server that implements one route, `POST /v1/systemone`.

OpenSkyDiver sends:

```json
{
  "state": {"text": "Task: ...", "context": {}},
  "questions": {
    "risk": {"type": "score", "instructions": "...", "criteria": ["Harmless: ...", "Hard to undo: ..."]},
    "target": {"type": "choice", "instructions": "...", "criteria": {"OK": "OK", "Cancel": "Cancel"}},
    "addressed_to_agent": {"type": "noul", "instructions": "...", "criteria": {"false": "...", "true": "..."}}
  }
}
```

Your server returns one answer per question:

```json
{
  "answers": {
    "risk": {"type": "score", "score": 0.4},
    "target": {"type": "choice", "choice": "OK", "probabilities": {"OK": 0.9, "Cancel": 0.1}},
    "addressed_to_agent": {"type": "noul", "noul": 0.97}
  }
}
```

`criteria` says what each answer means. A `noul` question may leave it out. `score` runs from 0 to the number of levels minus 1. `probabilities` is optional, but when present it must list every option.

## Cloudflare Clef

Clef is an Apache 2.0 model that reads screenshots, so both visual checks stay on. It does not fit on a typical Mac: Cloudflare tested it on one NVIDIA H200. On the GPU machine, run:

```bash
docker run --gpus all --shm-size 32g --ipc=host \
  -p 127.0.0.1:30000:30000 \
  -v ~/.cache/huggingface:/root/.cache/huggingface \
  lmsysorg/sglang:dev-clef \
  sglang serve --model-path Cloudflare/clef --host 0.0.0.0 --port 30000
```

This publishes the port only on the GPU machine itself. From your Mac, open an SSH tunnel with `ssh -N -L 30000:127.0.0.1:30000 <gpu-host>`, then use:

```bash
skydrift run --decider "systemone:http://127.0.0.1:30000?model=Cloudflare/clef&images=1" --text "open Safari"
```

`images=1` tells OpenSkyDiver that the server reads screenshots. Leave it out for text-only models.

## Cloud models

```bash
export OPENAI_API_KEY=...      # then use openai:gpt-6-luna
export TYPESAFE_API_KEY=...    # then use typesafe:jev-latest
export SUBQ_API_KEY=...        # then use subq:subq-snap-1.3
```

In the app, pick the model in **Settings > Decision model** and paste its key there.

All three receive your screenshots. If you don't want screenshots to leave your Mac for these checks, use a local model.

## Keys for your own server

- A server on this Mac (`127.0.0.1`, `localhost`, or `::1`) needs no key.
- When your server requires a key, set `SYSTEMONE_API_KEY`. OpenSkyDiver sends it as a bearer token.
- When `SYSTEMONE_API_KEY` is not set and the URL is a remote `https://` address, OpenSkyDiver sends `TYPESAFE_API_KEY` if you have one. It never sends that key to a local server or over plain `http://`. Set `SYSTEMONE_API_KEY` if the remote server is not TypeSafe's.

## Local model names

| Name | Job | Model |
| --- | --- | --- |
| Parachute | Pick a marked screen control | The latest local Kinglet-derived training candidate. This name identifies the candidate saved in Model Trainer. |
| Engine | Decide whether a partial request is ready | The OpenDive 22.7M timing checkpoint. |
| Wings | Classify a transcript for steering | The experimental intent classifier trained on the frozen Engine encoder. [Published Wings head](https://huggingface.co/jakemoshel/openskydiver-steering-head) |

## Kinglet 2B on Apple Silicon

Use the existing OpenDive checkout and Python environment to serve the cached LiquidAI D1-2B checkpoint. The server keeps the vision tower loaded on Metal, uses cached weights offline, and listens only on this Mac. The optional `--adapter PATH` loads a local OpenDive Kinglet adapter on the same vision-capable base.

```bash
PYTHONPATH=../opendive ../opendive/.venv/bin/python scripts/serve-kinglet.py
```

In **Settings → Models**, Kinglet is on by default and uses the local vision server on port 8001. The **Cloud model** menu is independent. New installs select Codex **By default** and use the existing ChatGPT sign-in. Submitted action requests go to the planner. Choose **As backup** to try local actions first or **Off** for local-only use. Stop and explicit dictation stay local. Existing custom `vision_decider` addresses still apply while Kinglet is enabled. Models shows the default server’s loading and ready states. Restart a previously running Kinglet server to get the loading status from the updated launcher. Kinglet handles bounded screen decisions and the app uses built-in rules to check actions. A terminal brain can use the same configuration with `--provider none --decider local`.

### Use Nano and Kinglet together

Set `ax_decider` to a loopback System One endpoint to let Nano choose among
native Accessibility controls when an exact name match fails. The app tries
its native controls and commands before falling back to vision. This endpoint
only selects Accessibility targets. The `decider` setting still controls
safety checks, and `vision_decider` controls Kinglet.

```toml
ax_decider = "systemone:http://127.0.0.1:18043"
```

For the packed MLX checkpoint, serve its local folder with
`python scripts/nano_mlx.py --weights /path/to/weights --port 18043`.

To use Kinglet for vision and the Local Gate Model for readiness, add these top-level fields to `~/.config/skydrift/config.toml` and restart the brain. CLI users can keep the separate Nano decision server at port 8000 for text decisions.

```toml
vision_decider = "systemone:http://127.0.0.1:8001?images=1"
timing_gate_url = "http://127.0.0.1:8001"
```

For “circle the Search button,” the local route checks the current Accessibility snapshot and can ask Kinglet to resolve the target from the screenshot. OpenSkyDiver drops the result if the displayed frame changes while Kinglet is deciding. Voice previews stay local. An optional backup model can handle a finalized request that the local route declines.

For a fresh checkout, run `scripts/setup-local-ai.sh` before `scripts/run-local-ai.sh`. The Local Gate Model uses the OpenDive 23M timing checkpoint, which downloads separately from Kinglet's action weights. The timing endpoint decides only readiness. If it is unavailable, OpenSkyDiver waits for the final transcript. Phonon Nano, OpenDive model weights, and the Liquid AI backbone keep their upstream terms.
