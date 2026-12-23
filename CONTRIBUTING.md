# Contributing

Start with [How to Contribute](coding-agents.md) for a walkthrough from finding an issue to syncing your local checkout after a merge, with guidance for people and coding agents.

Thanks for helping. A few rules keep this project safe to run on people's machines.

## Setup

Fork the repo on GitHub and start a branch from the current upstream `main`. See the [install guide](docs/install-update.md) for the Mac toolchain and local signing. To work on the menu bar app, build with `make app-debug` and open the app in `app/build/`. This registers the checkout’s Python service. Use a separate test checkout if you need to keep your regular app on a release.

For Python-only work, install dev dependencies and run the tests.


```bash
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python -e ".[dev]"
.venv/bin/python -m pytest
```

## Send a change

- Run `make test-python` for Python changes and `app/scripts/test.sh` for Swift changes. CI runs both on macOS.
- Open a PR against `main`. Describe the user-visible change, how you tested it, and any permission, signing, or model setup it affects. Include light and dark screenshots for UI changes where practical.
- For install and update issues, include the old and new app versions, macOS version, source or disk image install, and a redacted error. Report vulnerabilities privately using [SECURITY.md](SECURITY.md).

## Ship a release from main

Every shipment to `main` must produce a GitHub release so installed copies can find the update. After a direct push or PR merge, follow the [CI workflow](.github/workflows/ci.yml) for that commit through **Publish macOS preview**. Once tests and the secret scan pass, CI builds a new versioned preview and publishes `OpenSkyDiver.dmg` and `OpenSkyDiver.dmg.sha256` to [GitHub Releases](https://github.com/jakemoshel/openskydiver/releases).

Before calling the shipment complete, confirm the release tag points to the shipped commit, both assets are attached, and **Check for Updates** in an older app build offers the new version. If a run fails or is canceled, resolve the cause and rerun the workflow for that commit, then verify its release.

## After your PR merges

Update your local `main` from the original repository after every merge, including when you contribute from a fork. If the change affects the app or its local service, also rebuild and relaunch your local development app so you can use the change. Have your coding agent verify both the checkout and the running build before handing back. Follow the [post-merge update steps](coding-agents.md#5-update-your-local-checkout-and-app-after-the-merge).

## Rules

1. **Tests stay offline.** No network, no real screen injection. Use `providers/fake.py`, `decide/fake.py`, `httpx.MockTransport` and synthetic frames.
2. **Dry-run stays the default.** Anything that injects input must go through `act/executor.py`, the safety gate and the kill switch.
3. **No vendor SDKs.** Provider adapters use httpx directly and follow `providers/base.py` (`create(model, config)`, set `self.timing`, never put keys in errors).
4. **No remote telemetry or analytics,** ever. Local JSONL only.
5. **Pin exact versions** for any new dependency and explain why it is needed.
6. **No secrets in code, tests, fixtures or git history.**

## Changes to setup and defaults

Follow the first-run flow from the installer through macOS permissions, onboarding, and the first request. Share model setup controls between onboarding and Settings. Verify fresh setup, recovery when a dependency or download fails, and a returning user with a saved provider. For local inference, run a manual smoke test with the models already on disk and external network unavailable. Keep automated tests offline.

## Adding a provider

1. Add `src/skydrift/providers/<vendor>.py` with `create(model, config) -> Provider`.
2. Register the vendor alias in `providers/__init__.py` (`VENDORS`).
3. Add a key env var default in `config.py` (`DEFAULT_KEY_ENVS`) and a base URL if needed.
4. Add a mocked streaming test in `tests/test_providers.py`.

## Adding a decider

Implement `decide/base.py`'s `Decider` protocol in `decide/<name>.py` with `create(spec_rest, config)`, register it in `decide/__init__.py`, and test it with a mocked transport.

## Style

Python 3.11+, type hints, small modules, plain docstrings that say why. Run `pytest` before sending a change.
