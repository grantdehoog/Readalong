#!/usr/bin/env python3
"""Persistent, single-threaded MLX inference server — loads models ONCE and keeps
them resident, so callers never pay a per-request model reload.

Supports several Qwen3-TTS capabilities behind one endpoint:
  - VoiceDesign  (instruct = a voice *description*; each call designs a voice)
  - CustomVoice  (voice = a fixed named speaker; instruct = per-utterance emotion)
  - Voice cloning (ref_audio + ref_text → clone that exact timbre; 0.6B Base)

Why a custom server instead of `mlx_audio.server`: that one runs inference on a
worker thread, and the Qwen3-TTS path calls `mx.eval` there → crash ("no
Stream(gpu, 0) in current thread"; MLX streams are thread-local). We load + infer
on the MAIN thread (requests handled synchronously), which sidesteps the bug.

Run:
    .venv314/bin/python scripts/tts_server.py --port 8123 [--preload voicedesign clone06]

API:
    GET  /health  -> {"ok": true, "loaded": [...], "models": {key: path}}
    POST /v1/audio/speech  {model, input, instruct?, voice?, ref_audio?, ref_text?,
                            speed?, max_tokens?, response_format?}  -> audio bytes
`model` is a friendly key (below) or a local path. Cloning triggers when both
`ref_audio` (a local WAV path) and `ref_text` are given.
"""

from __future__ import annotations

import argparse
import json
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

# Friendly model keys → local snapshot paths.
MODEL_PATHS = {
    "voicedesign": "hf_models/mlx-community__Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16",
    "customvoice": "hf_models/Qwen__Qwen3-TTS-12Hz-1.7B-CustomVoice",
    "clone06": "hf_models/Qwen__Qwen3-TTS-12Hz-0.6B-Base",
}
_CACHE: dict[str, object] = {}


def get_model(key_or_path: str):
    path = MODEL_PATHS.get(key_or_path, key_or_path)
    if path not in _CACHE:
        from mlx_audio.tts.utils import load_model
        print(f"loading model (once): {path} ...", flush=True)
        t = time.time()
        _CACHE[path] = load_model(model_path=path)
        print(f"  resident after {time.time() - t:.1f}s", flush=True)
    return _CACHE[path]


def generate_wav(model_key: str, text: str, *, instruct=None, voice=None,
                 ref_audio=None, ref_text=None, speed=1.0, max_tokens=1200,
                 temperature=None, audio_format="wav") -> bytes:
    from mlx_audio.tts.generate import generate_audio

    model = get_model(model_key)
    kwargs = dict(text=text, model=model, speed=speed, max_tokens=max_tokens,
                  audio_format=audio_format, join_audio=True, verbose=False, save=True)
    if temperature is not None:       # lower = voice follows the description more closely / steadier
        kwargs["temperature"] = float(temperature)
    if ref_audio and ref_text:        # voice cloning (needs a speaker_encoder model, e.g. clone06)
        kwargs.update(ref_audio=ref_audio, ref_text=ref_text)
    if instruct:                      # VoiceDesign description OR CustomVoice emotion
        kwargs["instruct"] = instruct
    if voice:                         # CustomVoice fixed speaker (Qwen3-TTS uses `voice` as speaker)
        kwargs["voice"] = voice
    with tempfile.TemporaryDirectory() as d:
        generate_audio(file_prefix="seg", output_path=d, **kwargs)
        files = sorted(Path(d).glob(f"*.{audio_format}"))
        if not files:
            raise RuntimeError("model produced no audio file")
        joined = [f for f in files if f.stem == "seg"] or files
        return joined[0].read_bytes()


class Handler(BaseHTTPRequestHandler):
    server_version = "MLXInferenceServer/0.2"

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
            self._json({"ok": True, "loaded": list(_CACHE.keys()), "models": MODEL_PATHS})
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
        model_key = req.get("model") or "voicedesign"
        fmt = (req.get("response_format") or "wav").lower()
        try:
            t = time.time()
            audio = generate_wav(
                model_key, text,
                instruct=req.get("instruct"), voice=req.get("voice"),
                ref_audio=req.get("ref_audio"), ref_text=req.get("ref_text"),
                speed=float(req.get("speed", 1.0) or 1.0),
                max_tokens=int(req.get("max_tokens", 1200) or 1200),
                temperature=req.get("temperature"),
                audio_format=fmt,
            )
            dt = time.time() - t
        except Exception as exc:
            self._json({"error": f"{type(exc).__name__}: {exc}"}, 500)
            return
        self.send_response(200)
        self.send_header("Content-Type", f"audio/{fmt}")
        self.send_header("Content-Length", str(len(audio)))
        self.send_header("X-Render-Seconds", f"{dt:.2f}")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(audio)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8123)
    ap.add_argument("--model", help="Back-compat: a single model key/path to preload")
    ap.add_argument("--preload", nargs="*", default=[], help="Model keys/paths to preload")
    args = ap.parse_args()

    to_preload = list(args.preload) + ([args.model] if args.model else [])
    for m in to_preload:
        get_model(m)
    print(f"serving on http://{args.host}:{args.port}/  (single-threaded, main-thread inference)",
          flush=True)
    print(f"  model keys: {', '.join(MODEL_PATHS)}", flush=True)
    HTTPServer((args.host, args.port), Handler).serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
