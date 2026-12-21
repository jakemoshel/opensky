"""Cloud planning policy for the authenticated app-owned brain."""

import os
import tomllib
from pathlib import Path

from ..config import DEFAULT_BASE_URLS, Config, split_spec

CLOUD_VENDORS = frozenset({
    "codex", "openai", "anthropic", "gemini", "openrouter", "vercel-ai-gateway", "deepseek",
})


def standard_codex_setup(cfg: Config) -> bool:
    home = Path.home() / ".skydrift" / "codex-home"
    path = os.environ.get("SKYDRIFT_CODEX_HOME") or cfg.codex_home
    if not isinstance(path, str):
        return False
    configured = Path(path).expanduser()
    if configured != home or home.resolve() != home:
        return False
    # Account operations and inference share this dedicated config. Reject
    # routing and extension settings before the Codex subprocess starts.
    config = home / "config.toml"
    try:
        if config.exists():
            with config.open("rb") as f:
                settings = tomllib.load(f)
            if settings.keys() - {"projects", "notice", "tui"}:
                return False
        return not any((home / "workspace" / name).exists() for name in (".codex", "AGENTS.md"))
    except (OSError, ValueError):
        return False


class PlannerBlocked(ValueError):
    pass


class PlannerPolicy:
    def __init__(self, consent: str):
        self.consent = consent
        self.verified_spec = ""

    def status(self, cfg: Config) -> str:
        vendor, model = split_spec(cfg.provider)
        if vendor not in CLOUD_VENDORS or not model or self.consent != cfg.provider:
            return "setup_required"
        if vendor == "codex":
            if not standard_codex_setup(cfg):
                return "endpoint_unsupported"
        else:
            if cfg.base_url(vendor) != DEFAULT_BASE_URLS[vendor]:
                return "endpoint_unsupported"
            if not cfg.api_key(vendor):
                return "credentials_missing"
        return "ready" if self.verified_spec == cfg.provider else "verification_required"

    def require(self, cfg: Config, override: str | None = None) -> None:
        if override is not None and override != cfg.provider:
            raise PlannerBlocked("This task cannot change the cloud planner.")
        status = self.status(cfg)
        if status != "ready":
            raise PlannerBlocked({
                "setup_required": "Choose a cloud planner and accept its disclosure in Settings → Models.",
                "endpoint_unsupported": "This cloud endpoint is unsupported. Use the provider’s standard endpoint.",
                "credentials_missing": "Add the planner’s API key in Settings → Models.",
                "verification_required": "Verify the cloud planner in Settings → Models before sending a task.",
            }[status])


def failure_status(exc: Exception) -> str:
    """A user-safe status independent of provider response bodies."""
    import httpx

    status = getattr(getattr(exc, "response", None), "status_code", None) or getattr(exc, "status", None)
    if status in (401, 403):
        return "authentication_failed"
    if status in (400, 404):
        return "model_unavailable"
    if status == 429:
        return "rate_limited"
    if status is not None and status >= 500:
        return "provider_unavailable"
    if isinstance(exc, (TimeoutError, httpx.TimeoutException)):
        return "timeout"
    if isinstance(exc, httpx.NetworkError):
        return "offline"
    return "provider_unavailable"
