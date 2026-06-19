"""Tiny on-disk registry of enrolled (cloned) DashScope voices.

A cloned voice id is opaque (e.g. ``qwen-tts-vc-ratest-xxxx``) and is only valid on the
specific ``qwen3-tts-vc-*`` model it was enrolled against. So we persist, per friendly
name, both the ``voice_id`` and the ``model`` to call it with. The cloud TTS server reads
this file so ``--speech-url … voice=<name>`` transparently uses the clone.

Format (``out/cloud-voices.json`` by default):

```json
{
  "schema": "readalong-cloud-voices/1",
  "voices": {
    "grant": {"voice_id": "qwen-tts-vc-grant-ab12", "model": "qwen3-tts-vc-2026-01-22",
               "created": "2026-06-18T10:00:00Z", "source": "out/ref.wav"}
  }
}
```

Kept dependency-free (stdlib ``json``) and intentionally small; it is a convenience cache,
not a source of truth — DashScope itself owns the authoritative voice list.
"""

from __future__ import annotations

import json
import time
from pathlib import Path

SCHEMA = "readalong-cloud-voices/1"
DEFAULT_PATH = Path("out") / "cloud-voices.json"


def load_voice_store(path: Path | None = None) -> dict:
    """Load the full store, returning an empty skeleton if the file is missing/corrupt."""
    p = path or DEFAULT_PATH
    if not p.exists():
        return {"schema": SCHEMA, "voices": {}}
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        # A corrupt cache must not break synthesis; treat it as empty.
        return {"schema": SCHEMA, "voices": {}}
    if not isinstance(data, dict) or not isinstance(data.get("voices"), dict):
        return {"schema": SCHEMA, "voices": {}}
    return data


def load_voice_map(path: Path | None = None) -> dict[str, dict]:
    """Return just the ``name -> {voice_id, model, ...}`` mapping (what the server needs)."""
    return load_voice_store(path).get("voices", {})


def save_voice(
    name: str,
    voice_id: str,
    model: str,
    *,
    source: str = "",
    path: Path | None = None,
) -> Path:
    """Upsert one cloned voice under ``name`` and persist. Returns the file path.

    Re-enrolling the same ``name`` overwrites the prior entry (the new clone supersedes
    it), which is the least-surprising behavior for "I re-recorded my reference".
    """
    p = path or DEFAULT_PATH
    store = load_voice_store(p)
    store["schema"] = SCHEMA
    store.setdefault("voices", {})[name] = {
        "voice_id": voice_id,
        "model": model,
        "created": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "source": source,
    }
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(store, indent=2) + "\n", encoding="utf-8")
    return p


def remove_voice(name: str, path: Path | None = None) -> bool:
    """Drop ``name`` from the local store (does NOT delete it server-side). True if removed."""
    p = path or DEFAULT_PATH
    store = load_voice_store(p)
    if name in store.get("voices", {}):
        del store["voices"][name]
        p.write_text(json.dumps(store, indent=2) + "\n", encoding="utf-8")
        return True
    return False
