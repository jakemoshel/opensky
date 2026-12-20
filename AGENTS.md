# OpenSkyDiver

OpenSkyDiver is the macOS interface for a local voice-and-screen agent. The Swift app captures speech and screen frames. The Python brain routes intent, checks commands and emits screen annotations. Keep routing and timing inside the existing task and action entry points.

## Build and verify

- On Apple Silicon with macOS 14 or later, install Apple's Command Line Tools, Git and Python 3.11+ or uv. From a local clone run `make app`, then launch `app/build/OpenSkyDiver.app`.
- Start with `make brain-only` for Python work. Run `.venv/bin/python -m pytest -q` and `swift test --package-path app` for verification. A short local path avoids fixture shebang issues.
- The source build is not notarized. Have the user grant Microphone, Screen Recording and Accessibility, and enter their own model key. Avoid changing global Gatekeeper settings.
- For optional Phonon, the OpenDive timing gate and Kinglet, follow [decision-model setup](docs/decision-models.md#use-nano-and-kinglet-together). Keep model weights, API keys, local settings, and model transcripts out of the repository.
- For early execution changes, verify model wait/ready responses, cancellation, stale-frame rejection, and that the final transcript does not replay a drawing.

## Language boundaries

- The JSON Render overlay uses TypeScript. Keep model output constrained to its existing catalog.
- Swift owns the macOS capture, Accessibility, shortcuts, and overlay windows. Python owns the model workers and task routing. Keep these boundaries when improving the UI or latency. Consider Rust only for an isolated bottleneck after profiling identifies it.
