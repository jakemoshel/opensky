# Safety and privacy

**Before it acts**

- When a click comes from Tier 0, Tier 1, or a vision planner over a cached Accessibility snapshot, the safety gate knows the control's name and role. Controls matching `RISKY_LABEL` (such as "Delete", "Send", "Buy", or "Submit") ask you to confirm first.
- If a planner clicks an app with no Accessibility snapshot available, the decision model judges its risk instead. A vision-capable decider sees the screenshot; built-in rules and text-only models see only the task and command, so watch planner tasks and use dry run when unsure.
- Controls that only show, sort, play or close something (such as "Files changed" or "Order by date"), and shortcuts such as <kbd>⌘</kbd><kbd>1</kbd>, <kbd>⌘</kbd><kbd>B</kbd> and <kbd>⌘</kbd><kbd>W</kbd>, run without a question. The list is in `safety/gate.py`. In a terminal, <kbd>⌘</kbd><kbd>W</kbd> still asks.
- The gate asks before <kbd>⌘</kbd><kbd>Q</kbd>, a paste (except of a picture it just took), typing a line break outside an email body, typing into a terminal, a drag you did not ask for, and Return where it could send or submit something. Other typing runs without a question, because text alone submits nothing. Before it asks about Return, OpenSkyDiver checks which field has the focus: an address bar or a search field needs no question. Return runs without a question when you asked for it yourself: you said to search for the words just typed, or to send them in an AI app such as T3 Code, Claude, or ChatGPT. Saying "press enter" also counts as your yes. Otherwise chat apps, mail apps, and terminals always ask. It refuses piped scripts (`curl`/`wget … | sh`/`bash`/`zsh`/`python`), `sudo`, `rm` with a recursive flag (`-rf`, `-r -f`, `-R`, `--recursive`), `diskutil erase`, and `csrutil disable`.
- Drawing runs without a question. When you ask for a drawing, or the app in front shows the tools of a drawing app (Excalidraw, tldraw, Figma), tool keys, drags and clicks on the canvas just run. Named controls such as "Share", shortcuts with <kbd>⌘</kbd>, and Finder, terminal, mail and chat apps keep the usual checks.
- A decision model can only make a verdict stricter. It can't approve something a rule stopped.
- <kbd>Esc</kbd> twice within one second stops everything and releases held keys. In Drive mode, moving the mouse or typing also stops the current action.

**What leaves your Mac**

- With on-device voice, audio stays on your Mac and silence costs nothing. A Gemini Live session is different: it streams your voice and screen to the provider while it is active.
- Screenshots go to the planner you pick. A cloud decision model receives them too if you pick one; the default `opendecider-nano` runs locally on your Mac. With a local planner (e.g., Ollama) and local decider, nothing leaves your machine.
- When your question needs a whole page, the planner can read the text of the web page in front, including the part below the screen. That text goes to the same planner as the screenshots and is never written to the log.
- Password fields are excluded from Accessibility snapshots.
- There is no telemetry.
- A log of each request stays on your Mac, in `~/Library/Logs/Skydrift/sessions`: what you said, the text it typed, each step, and how long it took. Only your macOS user can read it, the newest 50 sessions are kept, and words spoken into a password field are left out. To read it, run `.venv/bin/skydrift log`. Delete the folder at any time.

**How it is isolated**

- By default, the app starts its own brain on `127.0.0.1` with a random free port and a new 32-byte bearer token on every launch. The brain closes any WebSocket connection without that token. MCP uses a separate local socket that only your macOS user can open.
- ChatGPT sign-in lives in `~/.skydrift/codex-home`. Your own `~/.codex` is never read, and Codex starts with its shell, plugins, hooks, and memories off. If it tries to call a tool, OpenSkyDiver stops the turn.
- API keys you enter in the app are stored in your login Keychain.

To report a vulnerability, see [SECURITY.md](../SECURITY.md).
