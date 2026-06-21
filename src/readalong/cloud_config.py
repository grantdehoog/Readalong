"""Load Alibaba Cloud Model Studio (DashScope) credentials for the cloud backend.

This is the BYOB-cloud counterpart to the local 48GB MLX models: instead of running
TTS/LLM locally, the pipeline talks to DashScope under the *user's own* API key. The
key and endpoints live in a gitignored ``secrets/dashscope.env`` (KEY=VALUE lines);
process environment variables override the file so CI / one-off runs can inject
credentials without touching disk.

Nothing here ever prints or logs the key — callers get it via :attr:`CloudConfig.api_key`
and send it only in the ``Authorization`` header built by :meth:`CloudConfig.auth_headers`.

The two base URLs matter because DashScope has two API surfaces:

- ``dashscope_base`` (``.../api/v1``) — the *native* DashScope REST API. TTS
  (``qwen3-tts-flash``) and voice cloning/enrollment live here.
- ``openai_base`` (``.../compatible-mode/v1``) — the OpenAI-compatible surface. The
  Qwen *chat* models (the LLM judge) are reachable here, so the existing
  ``--llm openai`` path works unchanged by pointing ``--llm-url`` at
  ``{openai_base}/chat/completions``.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path

# Repo-root-relative default location of the gitignored credentials file. Resolved from
# this module so it works regardless of the caller's working directory.
DEFAULT_ENV_PATH = Path(__file__).resolve().parents[2] / "secrets" / "dashscope.env"

# The env keys we read. Kept as constants so the loader, tests, and docs agree on names.
_KEY = "DASHSCOPE_API_KEY"
_HOST = "DASHSCOPE_API_HOST"
_OPENAI_BASE = "DASHSCOPE_OPENAI_BASE"
_DASHSCOPE_BASE = "DASHSCOPE_BASE"
_WORKSPACE_ID = "DASHSCOPE_WORKSPACE_ID"


@dataclass(frozen=True)
class CloudConfig:
    """Resolved DashScope credentials + endpoints. Immutable so it can be shared freely."""

    # ``repr=False`` keeps the secret out of the auto-generated repr, so an incidental
    # ``print(cfg)`` / f-string / log / traceback that includes this object never leaks the
    # user's BYO key (honoring this module's "nothing here ever prints the key" contract).
    # The attribute itself stays fully accessible for :meth:`auth_headers`.
    api_key: str = field(repr=False)
    host: str
    openai_base: str
    dashscope_base: str
    workspace_id: str

    def auth_headers(self, *, json: bool = True, sse: bool = False) -> dict[str, str]:
        """Build request headers for a DashScope call.

        ``Authorization: Bearer <key>`` is the only auth DashScope needs. The optional
        ``X-DashScope-WorkSpace`` is sent when a workspace id is configured so requests
        are billed/scoped to the right sub-workspace. ``X-DashScope-SSE: enable`` is set
        only for the streaming TTS variant (``sse=True``).
        """
        headers = {"Authorization": f"Bearer {self.api_key}"}
        if json:
            headers["Content-Type"] = "application/json"
        if self.workspace_id:
            headers["X-DashScope-WorkSpace"] = self.workspace_id
        if sse:
            headers["X-DashScope-SSE"] = "enable"
        return headers

    def tts_url(self) -> str:
        """Native multimodal-generation endpoint used by qwen3-tts-flash."""
        return f"{self.dashscope_base}/services/aigc/multimodal-generation/generation"

    def enrollment_url(self) -> str:
        """Native voice customization (enrollment / cloning) endpoint."""
        return f"{self.dashscope_base}/services/audio/tts/customization"

    def chat_url(self) -> str:
        """OpenAI-compatible chat-completions endpoint for the Qwen LLM judge."""
        return f"{self.openai_base}/chat/completions"


def _parse_env_file(path: Path) -> dict[str, str]:
    """Parse a minimal KEY=VALUE env file.

    Intentionally tiny (no python-dotenv dependency): blank lines and ``#`` comments are
    skipped, surrounding whitespace and a single layer of matching quotes are stripped.
    Lines without ``=`` are ignored rather than raising, so a stray note in the file does
    not break credential loading.
    """
    values: dict[str, str] = {}
    if not path.exists():
        return values
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        if key:
            values[key] = value
    return values


def load_cloud_config(env_path: Path | None = None) -> CloudConfig:
    """Load DashScope credentials, with process env overriding the file.

    Precedence (highest first): real environment variable, then the value in
    ``secrets/dashscope.env``. This lets a user export ``DASHSCOPE_API_KEY`` for a
    single run without editing the file, while keeping the file as the convenient
    default. Raises a clear, key-free error if no API key can be found.
    """
    path = env_path or DEFAULT_ENV_PATH
    file_values = _parse_env_file(path)

    def resolve(name: str, default: str = "") -> str:
        # Env var wins; fall back to the file; then the supplied default.
        return os.environ.get(name) or file_values.get(name, default)

    api_key = resolve(_KEY)
    if not api_key:
        raise RuntimeError(
            f"No DashScope API key found. Set {_KEY} in the environment or create "
            f"{path} with a line '{_KEY}=sk-...'. (The cloud backend is BYOB — bring "
            "your own Model Studio key.)"
        )

    host = resolve(_HOST)
    openai_base = resolve(_OPENAI_BASE)
    dashscope_base = resolve(_DASHSCOPE_BASE)
    # Derive missing bases from the host as a convenience, so a user can supply just the
    # key + host. The two suffixes are DashScope's fixed API surface paths.
    if host and not openai_base:
        openai_base = f"https://{host}/compatible-mode/v1"
    if host and not dashscope_base:
        dashscope_base = f"https://{host}/api/v1"

    return CloudConfig(
        api_key=api_key,
        host=host,
        openai_base=openai_base.rstrip("/"),
        dashscope_base=dashscope_base.rstrip("/"),
        workspace_id=resolve(_WORKSPACE_ID),
    )
