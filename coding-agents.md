# How to Contribute

You can help improve OpenSkyDiver by fixing a bug, adding a test, or making an instruction easier to follow. This guide works whether you write the patch yourself or work with a coding agent. The same review standards apply either way.

When working on Jake's behalf, follow the [direct-to-main shipping instructions](AGENTS.md#shipping-changes-for-jake). The fork and pull request steps below apply to outside contributors.

## 1. Pick a change you can verify

Check the [issues](https://github.com/jakemoshel/openskydiver/issues) and [pull requests](https://github.com/jakemoshel/openskydiver/pulls) for related work. A good first contribution has a concrete before and after. For example, “The disk-image instructions omit the command to check the download. Add the command and verify it against a published asset.”

For a bug, record the version, steps to reproduce, what you expected, and what happened. Use a sample that contains no private screen content, transcripts, or credentials. Discuss new dependencies, broad redesigns, and changes to permissions or model behavior before investing in a large patch. Use [private reporting](SECURITY.md) for vulnerabilities.

## 2. Make a branch

Fork the project on GitHub if you need your own copy to push to. Clone the fork, then create a branch for one contribution.

```sh
git clone https://github.com/YOUR-USERNAME/openskydiver.git
cd openskydiver
git remote add upstream https://github.com/jakemoshel/openskydiver.git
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

Review your diff, commit the intended files, and push your branch to your fork. On GitHub, open a pull request against `jakemoshel/openskydiver` on `main`. Explain the problem, what changed, and how you verified it. Link the issue if there is one. Call out changes to install, permissions, or model setup. Keep credentials, private logs, captures, and model weights out of the patch.

Use a draft PR if you want feedback before the change is ready. After review, update the same branch and rerun the affected checks. Small, clearly verified changes make it easier for maintainers to help.

## 5. Update your local checkout and app after the merge

After GitHub merges your PR, update the local checkout you used for the work. Save any uncommitted changes before switching branches. Run these commands from the repo root with a clean working tree.

```sh
git switch main &&
git fetch https://github.com/jakemoshel/openskydiver.git main &&
git merge --ff-only FETCH_HEAD &&
git merge-base --is-ancestor FETCH_HEAD HEAD &&
git log -1 --oneline
```

Fetching the original repository directly works even when `origin` points to your fork. The fast-forward check protects local commits. If it fails because the branches diverged, preserve your work and resolve the divergence before continuing. If you keep a personal fork, you can also sync its remote `main` through GitHub’s **Sync fork** control.

If the merge changes app or service behavior, update the app you use locally too. Finish any active task and quit the old app. From the updated checkout, rebuild, check the signature, and launch the new source build.

```sh
make app &&
codesign --verify --deep --strict app/build/OpenSkyDiver.app &&
open app/build/OpenSkyDiver.app
```

For repeat source builds, keep the same bundle path and signing identity so macOS can reuse its permissions. If you normally use the disk-image release, a pull still leaves that release installed. Use the source build for testing or build a fresh disk image with `make dmg` and follow the [install and update guide](docs/install-update.md) to replace the installed copy. Avoid running both copies together. Check that the rebuilt app connects to its service, then try the changed behavior.

If you are the coding agent, complete the local sync and any applicable app update before handing back. Report the local commit, which app bundle you actually launched and tested, and any step you could not verify.
