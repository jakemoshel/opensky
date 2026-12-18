<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.svg">
  <img src="docs/assets/hero-light.svg" alt="Skydrift. Say it. Your Mac does it. OpenSkydive: the open-source Skydive for Mac. It runs on the AI plan you already pay for." width="100%">
</picture>

<p align="center">
  <a href="https://github.com/Heman10x-NGU/skydrift-openskydive/stargazers"><img src="https://img.shields.io/github/stars/Heman10x-NGU/skydrift-openskydive?style=flat&color=4FA3DC&label=stars" alt="GitHub stars"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-4FA3DC?style=flat" alt="macOS 14 or later">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-4FA3DC?style=flat" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/telemetry-none-4FA3DC?style=flat" alt="No telemetry">
</p>

**Skydrift (OpenSkydive) is a voice and screen agent for your Mac.** You talk. It opens the page, clicks the button, types the words, and draws the picture, in the apps you already use.

<!-- DEMO: put docs/assets/demo.gif here, linked to the launch video. -->

- It runs on what you already pay for: a ChatGPT, Claude, or Google Antigravity plan, an API key, or a free model on your own Mac.
- It is fast where it counts. Common requests never reach a cloud model, so they run in about 8 milliseconds.
- Your voice never leaves your Mac. Speech turns into text on the Neural Engine (the part of Apple's chip made for AI).

## Things to say

| Say this | What happens |
|---|---|
| "Open arXiv and search for papers on always-on agents" | The results page opens, with no model call |
| "Open the first paper" | It opens as a web page, which loads faster than the PDF |
| "Split the window and open Excalidraw" | The paper stays on the left, and the canvas opens on the right |
| "Explain this paper in a drawing" | It reads the whole paper and draws one diagram |
| "Show my pull requests in vLLM" | Your own pull requests open on GitHub |
| "Tweet that I am talking to my Mac" | The post is filled in and waits for you |
| "How do I export this as a PDF?" | It points at the right button on your screen |

## Quick start

### Download the app

You need an Apple Silicon Mac with macOS 14 or later.

1. Download [Skydrift.dmg](https://github.com/Heman10x-NGU/skydrift-openskydive/releases/latest/download/Skydrift.dmg), open it, and drag Skydrift into Applications.
2. Open Skydrift. Your Mac blocks it the first time, because Apple has not checked this app.
3. Go to System Settings > Privacy & Security, scroll down, and click **Open Anyway**.

If you prefer not to do that, build it yourself.

### Build it yourself

You need macOS 14 or later, Python 3.11 or later (or [uv](https://docs.astral.sh/uv/)), and Apple's Command Line Tools (`xcode-select --install`). An Apple Silicon Mac is best.

```bash
git clone https://github.com/Heman10x-NGU/skydrift-openskydive.git && cd skydrift-openskydive
make app
open app/build/Skydrift.app
```

### The first run

Three screens help you allow the permissions, download the two local models (about 2.2 GB), and connect your AI plan. Then press <kbd>⌃</kbd><kbd>Space</kbd> and talk.

Press <kbd>Esc</kbd> twice to stop everything.

`make app` creates a signing certificate on your Mac once, so it may ask for your Mac password. To look around first without a key or any permission, run `make demo`.

To build the installer yourself, run `make dmg` (it needs uv). It writes `app/build/Skydrift.dmg`, which carries its own Python.

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/flow-dark.svg">
  <img src="docs/assets/flow-light.svg" alt="You speak. Your Mac turns it into text. Then instant rules, a small local model, or your own AI model decide what to do. Every step passes a safety check before your Mac does it." width="100%">
</picture>

Skydrift tries the fastest way first. Instant rules handle what they know, a small local model handles near matches, and your AI model gets only the work that needs real thinking.

## Speed

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/speed-dark.svg">
  <img src="docs/assets/speed-light.svg" alt="Measured on an Apple M4: a shortcut takes 7.6 ms, speech to text 38 ms, the local model 54 ms, and ChatGPT looking at the screen and clicking 2.9 seconds." width="100%">
</picture>

The pause that tells Skydrift you have finished talking adds about 0.66 seconds. [How each number was measured, with raw samples](docs/latency.md).

### Try Earlybird while holding the talk key

Earlybird runs locally in a separate Python environment. With **Hold to talk**, Skydrift can start planning while you speak and open a named app or scroll when it hears a clear instruction. The selected planner can receive unfinished speech and a screenshot during this mode. Other actions use the finished transcript.

From this checkout, create the optional local integration with [uv](https://docs.astral.sh/uv/):

```bash
earlybird_root="$HOME/.skydrift"
mkdir -p "$earlybird_root"
git clone https://github.com/sahilmahendrakar/earlybird.git "$earlybird_root/earlybird-model"
git -C "$earlybird_root/earlybird-model" checkout --detach ac67d66a4fde5bb6a371f1967cc5a7e6e4e212aa
uv venv --python 3.12 "$earlybird_root/earlybird-venv"
uv pip install --python "$earlybird_root/earlybird-venv/bin/python" \
  torch==2.16.0 transformers==5.27.1
"$earlybird_root/earlybird-venv/bin/python" - "$PWD" "$earlybird_root" <<'PYTHON'
import json
import sys
from pathlib import Path

checkout, runtime = map(Path, sys.argv[1:])
manifest = Path.home() / "Library/Application Support/Skydrift/models/earlybird.json"
manifest.parent.mkdir(parents=True, exist_ok=True)
with manifest.open("x") as file:
    json.dump({
        "python": str(runtime / "earlybird-venv/bin/python"),
        "worker": str(checkout / "src/skydrift/earlybird_worker.py"),
        "model": str(runtime / "earlybird-model/release/earlybird"),
    }, file, indent=2)
PYTHON
```

Reopen Skydrift, use the English speech model, and select **Hold to talk**. Removing the optional manifest restores the standard speech pipeline.

## Use the plan you have

| You have | How it connects |
|---|---|
| ChatGPT Plus or Pro | Sign in from the app. It uses your plan through the Codex CLI |
| Claude Pro or Max | Claude Code uses Skydrift as its tool. One command |
| Claude Max, Ultra, or Team | Your monthly API credits, with an API key |
| Google Antigravity | The Antigravity CLI uses Skydrift as its tool. One command |
| An API key | OpenAI, Anthropic, Gemini, OpenRouter, DeepSeek, or Vercel AI Gateway |
| None of these | A local model through [Ollama](https://ollama.com/). Nothing leaves your Mac |

To connect your own agent, run its line from this folder:

```bash
claude mcp add skydrift -- "$PWD/.venv/bin/skydrift" mcp
```

```bash
codex mcp add skydrift -- "$PWD/.venv/bin/skydrift" mcp
```

```bash
agy mcp add skydrift "$PWD/.venv/bin/skydrift" mcp
```

For Vercel AI Gateway, choose it in **Settings → Models** and enter your Gateway API key there. The CLI reads `AI_GATEWAY_API_KEY` from the environment. Token Pass users can choose a vision model from their available list.

Keep the app open, and ask your agent to use Skydrift. [Every model and setting](docs/models.md).

## You stay in control

- <kbd>Esc</kbd> twice stops everything, and so does moving your mouse in Drive mode.
- It asks before it sends, posts, buys, or deletes something. You can turn the questions off in Settings.
- It refuses `sudo`, `rm -rf`, and scripts piped into a shell.
- It never reads password fields, and it has no telemetry.
- With a cloud model, screenshots and the text of a page you ask about go to the provider you pick. With a local model they stay on your Mac.

[All the safety rules, and what leaves your Mac](docs/safety.md).

## Status

This is version 0.1.0. If something breaks, [open an issue](https://github.com/Heman10x-NGU/skydrift-openskydive/issues). `.venv/bin/skydrift log` shows what happened in your last session.

To contribute, read [CONTRIBUTING.md](CONTRIBUTING.md) and run `make test`. More detail is in [decision models](docs/decision-models.md) and [latency](docs/latency.md).

## License

[MIT](LICENSE). Notices for third-party code are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Skydrift is an independent project and is not affiliated with OpenAI.

<p align="center"><b>If you like the repo, <a href="https://github.com/Heman10x-NGU/skydrift-openskydive">give it a star ⭐</a></b><br>It helps other people find it.</p>
