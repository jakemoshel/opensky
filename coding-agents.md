# How to Contribute

You can help improve OpenSkyDrive by fixing a bug, adding a test, or making an instruction easier to follow. This guide works whether you write the patch yourself or work with a coding agent. The same review standards apply either way.

## 1. Pick a change you can verify

Check the [issues](https://github.com/jakemoshel/opensky/issues) and [pull requests](https://github.com/jakemoshel/opensky/pulls) for related work. A good first contribution has a concrete before and after. For example, “The disk-image instructions omit the command to check the download. Add the command and verify it against a published asset.”

For a bug, record the version, steps to reproduce, what you expected, and what happened. Use a sample that contains no private screen content, transcripts, or credentials. Discuss new dependencies, broad redesigns, and changes to permissions or model behavior before investing in a large patch. Use [private reporting](SECURITY.md) for vulnerabilities.

## 2. Make a branch

Fork the project on GitHub if you need your own copy to push to. Clone the fork, then create a branch for one contribution.

```sh
git clone https://github.com/YOUR-USERNAME/opensky.git
cd opensky
git remote add upstream https://github.com/jakemoshel/opensky.git
git fetch upstream main
git switch -c fix/setup-example upstream/main
```

In an existing checkout, run `git status --short` and `git remote -v` first. Preserve changes already in progress. Use a separate branch or worktree when you need a clean starting point. See [CONTRIBUTING.md](CONTRIBUTING.md) for the Python environment and [the install guide](docs/install-update.md) for the Mac toolchain.

## 3. Find the code and make the change

- **App and UI.** Start in `app/Sources/SkydriftApp` or `app/Sources/SkydriftClient`. Follow [DESIGN.md](DESIGN.md) for UI work.
- **Python service.** Start in `src/skydrift` for routing, models, and task execution. Keep desktop commands behind the existing safety checks.
- **Docs and onboarding.** Start with [README.md](README.md), [AGENTS.md](AGENTS.md), or `docs/`. Try the instruction you’re changing, then make sure its links and commands match the current repo.

Read an existing test near the behavior before changing it. For a bug fix, prefer a focused test that fails before the fix and passes afterward. Use synthetic inputs and mocked providers. See [the project rules](CONTRIBUTING.md#rules) for details.

### If you work with a coding agent

Give it the issue link or reproduction steps, the expected result, and the boundaries of the task. For example, “Fix the outdated install command in the setup docs. Check it against the current Makefile, leave app code alone, and show me the diff and what you verified.”

If you are the agent, inspect the checkout and its instructions first. Follow the existing design and safety rules, keep unrelated edits intact, and validate the change through its normal entry point. Ask the contributor to handle any macOS approval or credential entry. Before handing back, report the files changed, the checks you ran, and which checks are still open. Get the contributor’s go-ahead before publishing if they haven’t already authorized it.

## 4. Test and open a pull request

Run the checks that match your change. GitHub CI runs both suites on macOS.

```sh
make test-python
app/scripts/test.sh
git diff --check
```

For UI changes, include light and dark screenshots with sample data when practical. For docs-only changes, check links and run the commands you modified where practical. If you lack an Apple Silicon Mac, say which checks you couldn’t run.

Review your diff, commit the intended files, and push your branch to your fork. On GitHub, open a pull request against `jakemoshel/opensky` on `main`. Explain the problem, what changed, and how you verified it. Link the issue if there is one. Call out changes to install, permissions, or model setup. Keep credentials, private logs, captures, and model weights out of the patch.

Use a draft PR if you want feedback before the change is ready. After review, update the same branch and rerun the affected checks. Small, clearly verified changes make it easier for maintainers to help.
