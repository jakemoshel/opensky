# OpenSkyDiver

<img src="docs/assets/openskydiver.png" alt="OpenSkyDiver app icon" width="96" height="96">

Local-first voice and screen annotations for Apple Silicon Macs. Forked from [Skydrift / OpenSkydive](https://github.com/Heman10x-NGU/skydrift-openskydive).

## Things to say

| Say this | What happens |
|---|---|
| "Open arXiv and search for papers on always-on agents" | The results page opens, with no model call |
| "Open the first paper" | It opens as a web page, which loads faster than the PDF |
| "Split the window and open Excalidraw" | The paper stays on the left, and the canvas opens on the right |
| "Circle the black box" | It marks the dark rectangle on the current display |
| "Show my pull requests in vLLM" | Your own pull requests open on GitHub |
| "Tweet that I am talking to my Mac" | The post is filled in and waits for you |
| "How do I export this as a PDF?" | It points at the right button on your screen |

[Install, update, or roll back](docs/install-update.md) · [GitHub Releases](https://github.com/jakemoshel/opensky/releases)

## Install from source

An agent can run the commands below on an Apple Silicon Mac with macOS 14+, Apple's Command Line Tools, Git, and Python 3.11+ or uv. Clone into a local development directory outside file-sync folders.

```bash
git clone https://github.com/jakemoshel/opensky.git
cd opensky
make app
open app/build/OpenSkyDiver.app
```

The source build is locally signed or ad hoc signed. It is not notarized. An agent can build and launch it, but you grant Microphone, Screen Recording, and Accessibility in System Settings. Follow macOS's approval flow if it blocks the first launch. Enter any provider key in OpenSkyDiver's Model settings. The default speech engine works without the optional Phonon manifest.

For Phonon Nano, the Local Gate Model, and Kinglet vision, run `scripts/setup-local-ai.sh` and then `scripts/run-local-ai.sh`. See [local model setup](docs/decision-models.md#use-nano-and-kinglet-together). Model weights are downloaded separately under their publishers' terms.

### The first run

### First run

1. Choose **Allow** beside each feature you want. Accessibility enables clicks and typing. Screen Recording enables visual guidance. Microphone is optional for speaking. Approve each request in macOS and reopen the app if asked.
2. Download voice recognition if you want to speak. Select a planner or finish and return to **Settings → Models** later. Cloud providers can receive requests and screenshots.
3. Open the menu bar panel and type **Open Calculator**. Try **Circle the black box** with a dark rectangle visible. Press **Esc twice** to stop an active task.

Use **Permissions…** in the app menu to revisit setup. If access is missing, check **Settings → System** and run `make doctor`. [Agent instructions and troubleshooting](AGENTS.md)

To build the installer yourself, run `make dmg` (it needs uv). It writes `app/build/OpenSkyDiver.dmg`, which carries its own Python.

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/flow-dark.svg">
  <img src="docs/assets/flow-light.svg" alt="You speak. Your Mac turns it into text. Then instant rules, a small local model, or your own AI model decide what to do. Every step passes a safety check before your Mac does it." width="100%">
</picture>

OpenSkyDiver tries the fastest way first. Instant rules handle what they know, a small local model handles near matches, and your AI model gets only the work that needs real thinking.

## Speed

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/speed-dark.svg">
  <img src="docs/assets/speed-light.svg" alt="Measured on an Apple M4: a shortcut takes 7.6 ms, speech to text 38 ms, the local model 54 ms, and ChatGPT looking at the screen and clicking 2.9 seconds." width="100%">
</picture>

The pause that tells OpenSkyDiver you have finished talking adds about 0.66 seconds. [How each number was measured, with raw samples](docs/latency.md).

### Try Earlybird while holding the talk key

Earlybird runs locally in a separate Python environment. With **Hands-free**, a pause after speaking submits the request. With **Hold to talk**, releasing the shortcut submits it. The selected planner can receive unfinished speech and a screenshot during **Hold to talk** to prepare a plan. If the optional Local Gate Model is configured, OpenSkyDiver can start a supported request during Hold to Talk. The timing model judges readiness, and the normal local rules or planner use the current screenshot and task context. Matching final speech does not repeat the first step.

Use [uv](https://docs.astral.sh/uv/) and a local [Earlybird checkout](https://github.com/sahilmahendrakar/earlybird) at revision `ac67d66a4fde5bb6a371f1967cc5a7e6e4e212aa`:

```bash
scripts/setup-earlybird.sh ../earlybird
```

Reopen OpenSkyDiver, use the English speech model, and select **Hold to talk**. Removing the optional manifest restores the standard speech pipeline.

## Run offline

OpenSkyDiver starts in **Kinglet** mode. Set up Phonon Nano and the local Kinglet server using the [local model setup](docs/decision-models.md#kinglet-2b-on-apple-silicon). The Local Gate Model decides when a supported request is ready, Kinglet handles bounded screen decisions, and built-in rules check actions. An optional cloud backup can handle finalized requests that need more than the local actions can do.

## Use the plan you have

| You have | How it connects |
|---|---|
| ChatGPT Plus or Pro | Sign in from the app. It uses your plan through the Codex CLI |
| Claude Pro or Max | Claude Code uses OpenSkyDrive as its tool. One command |
| Claude Max, Ultra, or Team | Your monthly API credits, with an API key |
| Google Antigravity | The Antigravity CLI uses Skydrift as its tool. One command |
| An API key | OpenAI, Anthropic, Gemini, OpenRouter, DeepSeek, or Vercel AI Gateway |
| Kinglet | Supported local actions without a cloud backup |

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

Keep the app open, and ask your agent to use the `skydrift` tools. [Every model and setting](docs/models.md).

Open **Settings → Model Logs** to see recent calls, filter by **Local** or **Cloud**, and check latency and token counts. The records stay on this Mac.

## You stay in control

- <kbd>Esc</kbd> twice stops everything, and so does moving your mouse in Drive mode.
- It asks before it sends, posts, buys, or deletes something. You can turn the questions off in Settings.
- It refuses `sudo`, `rm -rf`, and scripts piped into a shell.
- Keep passwords and private content off screen while using visual guidance.
- With a cloud model, screenshots and the text of a page you ask about go to the provider you pick. With a local model they stay on your Mac.

[All the safety rules, and what leaves your Mac](docs/safety.md).

## Status

Report bugs in [OpenSkyDrive issues](https://github.com/jakemoshel/opensky/issues). Include your macOS version, build and a minimal reproduction. Remove private text, screenshots, tokens and paths. Use [private reporting](SECURITY.md) for vulnerabilities.

To contribute, read [CONTRIBUTING.md](CONTRIBUTING.md) and run `make test`. More detail is in [decision models](docs/decision-models.md) and [latency](docs/latency.md).

## License

[MIT](LICENSE). Notices for third-party code are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). OpenSkyDiver is an independent project and is not affiliated with OpenAI.

<p align="center"><b>If you like the repo, <a href="https://github.com/Heman10x-NGU/skydrift-openskydive">give it a star ⭐</a></b><br>It helps other people find it.</p>
