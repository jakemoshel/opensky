# Skydrift: one-word entry points. Everything stays inside this folder (.venv, app/build).
PY := .venv/bin/python
CLI := $(PY) -m skydrift.cli

# The local decision model gets its own venv, outside this folder (src/skydrift/decider_install.py).
DECIDER := $(HOME)/.skydrift/decider-venv/bin/opendecider
DECIDER_MODEL := manjunathshiva/opendecider-nano
DECIDER_REVISION := 1e1f0a7322e446c5ae9bbe840df11680f18a752a

.PHONY: app app-debug brain-only sign-cert dmg open brain decider decider-install doctor demo test test-python test-swift clean help

help:
	@echo "make sign-cert   create persistent local 'Skydrift Dev' code-signing cert in Login Keychain"
	@echo "make app         Python brain + OpenSkyDiver.app in one go (scripts/install.sh)"
	@echo "make app-debug   same, with a faster debug build of the app"
	@echo "make dmg         build app/build/OpenSkyDiver.dmg, an installer that carries its own Python"
	@echo "make open        open app/build/OpenSkyDiver.app"
	@echo "make doctor      check permissions, keys and models, with fixes in plain words"
	@echo "make demo        safe dry run in the terminal with the scripted demo model (no key)"
	@echo "make brain       run the brain on ws://127.0.0.1:8765 (the app starts one by itself)"
	@echo "make decider     install and run the default decision model, OpenDecider nano, on http://127.0.0.1:8000"
	@echo "                 (first run downloads 0.8 GB; after that the app starts it by itself)"
	@echo "make decider-install   download that model without starting it (the app's first run does this)"
	@echo "make test        Python tests and Swift tests"
	@echo "make clean       remove .venv and build output"

sign-cert:
	app/scripts/sign-cert.sh

app:
	scripts/install.sh

app-debug:
	scripts/install.sh --debug

brain-only:
	scripts/install.sh --brain

dmg:
	app/scripts/dmg.sh

open:
	open app/build/OpenSkyDiver.app

$(PY):
	scripts/install.sh --brain

brain: $(PY)
	$(CLI) serve

# Everything `make decider` needs, without starting it. Also available in Settings → Models.
decider-install: $(PY)
	$(PY) -m skydrift.decider_install

decider: decider-install
	"$(DECIDER)" serve --model $(DECIDER_MODEL) --revision $(DECIDER_REVISION) --host 127.0.0.1 --port 8000

doctor: $(PY)
	$(CLI) doctor

demo: $(PY)
	$(CLI) run --provider fake:demo --decider local --text "show me a dry run"

test: test-python test-swift

test-python: $(PY)
	$(PY) -m pip install --quiet --disable-pip-version-check -e '.[dev]' 2>/dev/null || uv pip install --quiet --python $(PY) -e '.[dev]'
	$(PY) -m pytest -p no:cacheprovider

test-swift:
	app/scripts/test.sh

clean:
	rm -rf .venv app/build app/.build
