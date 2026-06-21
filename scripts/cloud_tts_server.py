#!/usr/bin/env python3
"""Drop-in CLOUD TTS server — same HTTP contract as scripts/tts_server.py, but backed
by Alibaba Cloud Model Studio (DashScope) instead of a local 48GB MLX model.

The pipeline (``readalong narrate`` / ``scripts/render_book.py``) talks to a TTS server
purely over ``POST /v1/audio/speech`` → WAV bytes. By exposing the *identical* endpoint,
this server lets the existing pipeline render against the cloud with **no code change** —
just point ``--speech-url`` at this server. No local models, no GPU, no model download.

API (mirrors tts_server.py):
    GET  /health  -> {"ok": true, "backend": "dashscope", "model": ..., "voices": {...}}
    POST /v1/audio/speech  {input, voice?, instruct?, model?, speed?, response_format?}
        -> WAV bytes (16-bit mono, canonical header)

``voice`` accepts a friendly alias (narrator, warm-female, calm, …) or any real DashScope
voice id (Ethan, Cherry, …) or an enrolled clone id. ``instruct`` is an optional
delivery directive (mood/pacing) merged into the request for instruct-capable models.
``speed`` is accepted for contract-compatibility; DashScope qwen3-tts-flash has no speed
knob, so it is recorded in a response header but not applied (we do not silently alter
audio length). Credentials come from secrets/dashscope.env (see readalong.cloud_config).

Run:
    .venv314/bin/python scripts/cloud_tts_server.py --port 8124
Then render with: --speech-url http://127.0.0.1:8124/v1/audio/speech
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))

from readalong.cloud_config import load_cloud_config  # noqa: E402
from readalong.cloud_tts import (  # noqa: E402
    DEFAULT_TTS_MODEL,
    DEFAULT_VOICE,
    VOICE_ALIASES,
    CloudTtsClient,
)
from readalong.cloud_voices import load_voice_map  # noqa: E402

# Populated in main() so the handler (which the stdlib instantiates per request) can read
# shared, already-constructed state without rebuilding a client/config each call.
_CLIENT: CloudTtsClient | None = None
_CLONE_VOICES: dict[str, dict] = {}


def _header_safe(value) -> str:
    """Make an arbitrary (possibly user-supplied) value safe to put in an HTTP header.

    stdlib ``BaseHTTPRequestHandler.send_header`` neither rejects CR/LF in the value
    (allowing header injection / response splitting) nor handles non-latin-1 characters
    (a Chinese voice id would raise ``UnicodeEncodeError`` and break the response). Both
    matter because ``voice``/``speed``/``response_format`` come straight from the request
    body. We strip CR/LF and any other control chars and coerce to latin-1 so the value is
    always a single, encodable header line.
    """
    s = str(value)
    # Drop CR, LF, and other C0/C1 control chars (anything that could start a new header).
    s = "".join(ch for ch in s if ch >= " " and ch != "\x7f")
    # send_header encodes as latin-1; replace anything outside that range so it never raises.
    return s.encode("latin-1", "replace").decode("latin-1")


def _resolve_request_voice(voice: str | None) -> tuple[str, str | None]:
    """Resolve a requested voice name to (voice_id, override_model).

    Order: enrolled clone (from out/cloud-voices.json) wins, because a clone id is only
    valid on its own VC model; then friendly aliases / raw DashScope ids handled by the
    client. Returns an override model when the voice is a clone (its target VC model).
    """
    if voice:
        entry = _CLONE_VOICES.get(voice.strip())
        # A hand-edited registry entry may be missing voice_id; fall through to the raw
        # name in that case rather than raising a KeyError on the request path.
        if entry and entry.get("voice_id"):
            return entry["voice_id"], entry.get("model")
    return (voice or DEFAULT_VOICE), None


class Handler(BaseHTTPRequestHandler):
    server_version = "CloudTtsServer/0.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("  " + (fmt % args) + "\n")

    def _json(self, obj, status=200):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/health"):
            assert _CLIENT is not None
            self._json({
                "ok": True,
                "backend": "dashscope",
                "model": _CLIENT.model,
                "voices": VOICE_ALIASES,
                "clones": sorted(_CLONE_VOICES),
            })
        else:
            self._json({"error": "not found"}, 404)

    def do_POST(self):
        if not self.path.startswith("/v1/audio/speech"):
            self._json({"error": "not found"}, 404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        try:
            req = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            self._json({"error": "invalid JSON"}, 400)
            return
        text = (req.get("input") or "").strip()
        if not text:
            self._json({"error": "input required"}, 400)
            return

        assert _CLIENT is not None
        voice_id, override_model = _resolve_request_voice(req.get("voice"))
        instruct = req.get("instruct") or None
        model = req.get("model") or override_model  # explicit model wins; else clone's VC model
        speed = req.get("speed")
        try:
            t = time.time()
            audio = _CLIENT.synthesize(text, voice=voice_id, model=model, instruct=instruct)
            dt = time.time() - t
        except Exception as exc:  # noqa: BLE001 - report a clean, key-free error to the client
            self._json({"error": f"{type(exc).__name__}: {exc}"}, 502)
            return

        fmt = (req.get("response_format") or "wav").lower()
        self.send_response(200)
        self.send_header("Content-Type", _header_safe(f"audio/{fmt}"))
        self.send_header("Content-Length", str(len(audio)))
        self.send_header("X-Render-Seconds", f"{dt:.2f}")
        self.send_header("X-TTS-Backend", "dashscope")
        self.send_header("X-TTS-Voice", _header_safe(voice_id))
        if speed not in (None, "", 0):
            # Contract-compat only: surface that a speed was requested but not applied.
            self.send_header("X-Speed-Ignored", _header_safe(speed))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(audio)


def main() -> int:
    global _CLIENT, _CLONE_VOICES
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8124)
    ap.add_argument("--model", default=DEFAULT_TTS_MODEL, help="DashScope TTS model id")
    ap.add_argument("--language-type", default="English",
                    help="DashScope language_type hint (English, Chinese, ...)")
    ap.add_argument("--voices-file", type=Path, default=ROOT / "out" / "cloud-voices.json",
                    help="JSON map of enrolled clone voices (name -> {voice_id, model})")
    ap.add_argument("--timeout", type=float, default=120.0)
    args = ap.parse_args()

    cfg = load_cloud_config()  # raises a clear error if no key is configured
    _CLIENT = CloudTtsClient(config=cfg, model=args.model,
                             language_type=args.language_type, timeout=args.timeout)
    _CLONE_VOICES = load_voice_map(args.voices_file)

    print(f"cloud TTS server (DashScope) on http://{args.host}:{args.port}/", flush=True)
    print(f"  model: {args.model}   host: {cfg.host}", flush=True)
    print(f"  voice aliases: {', '.join(sorted(VOICE_ALIASES))}", flush=True)
    if _CLONE_VOICES:
        print(f"  cloned voices: {', '.join(sorted(_CLONE_VOICES))}", flush=True)
    print(f"  default voice: {DEFAULT_VOICE}", flush=True)
    HTTPServer((args.host, args.port), Handler).serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
