#!/usr/bin/env python3
"""Persistent, single-threaded MLX TTS server — loads a model ONCE and keeps it
resident, so the read-along pipeline never pays a per-chunk model reload.

Why a custom server instead of `mlx_audio.server`: that server runs inference in
a worker thread, and the Qwen3-TTS VoiceDesign path calls `mx.eval` there, which
crashes with "There is no Stream(gpu, 0) in current thread" (MLX streams are
thread-local). We load the model and generate on the *main* thread (requests are
handled synchronously), which sidesteps the bug and is plenty fast — rendering is
sequential anyway.

Run:
    .venv314/bin/python scripts/tts_server.py \
        --model hf_models/mlx-community__Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16 \
        --port 8123

API (OpenAI-speech compatible, plus `instruct`):
    GET  /health                      -> {"ok": true, "model": "..."}
    POST /v1/audio/speech  {input, instruct?, voice?, speed?, max_tokens?,
                            response_format?}  -> WAV (or requested) bytes
"""

from __future__ import annotations

import argparse
import json
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

MODEL = None          # loaded once in main()
MODEL_NAME = ""
SAMPLE_RATE = 24000


def _generate_wav(text: str, instruct: str | None, voice: str | None,
                  speed: float, max_tokens: int, audio_format: str) -> bytes:
    from mlx_audio.tts.generate import generate_audio

    with tempfile.TemporaryDirectory() as d:
        generate_audio(
            text=text,
            model=MODEL,                      # already-loaded instance — no reload
            instruct=instruct or None,
            voice=voice or "af_heart",
            speed=speed,
            max_tokens=max_tokens,
            output_path=d,
            file_prefix="seg",
            audio_format=audio_format,
            join_audio=True,
            verbose=False,
            save=True,
        )
        files = sorted(Path(d).glob(f"*.{audio_format}"))
        if not files:
            raise RuntimeError("model produced no audio file")
        # join_audio writes one combined file; if a model shards, take the join.
        joined = [f for f in files if f.stem == "seg"] or files
        return joined[0].read_bytes()


class Handler(BaseHTTPRequestHandler):
    server_version = "MLXTTSServer/0.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("  " + (fmt % args) + "\n")

    def _json(self, obj, status=200):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/health"):
            self._json({"ok": True, "model": MODEL_NAME})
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
        fmt = (req.get("response_format") or "wav").lower()
        try:
            t = time.time()
            audio = _generate_wav(
                text=text,
                instruct=req.get("instruct"),
                voice=req.get("voice"),
                speed=float(req.get("speed", 1.0) or 1.0),
                max_tokens=int(req.get("max_tokens", 1200) or 1200),
                audio_format=fmt,
            )
            dt = time.time() - t
        except Exception as exc:  # surface model errors to the client cleanly
            self._json({"error": f"{type(exc).__name__}: {exc}"}, 500)
            return
        self.send_response(200)
        self.send_header("Content-Type", f"audio/{fmt}")
        self.send_header("Content-Length", str(len(audio)))
        self.send_header("X-Render-Seconds", f"{dt:.2f}")
        self.end_headers()
        self.wfile.write(audio)


def main() -> int:
    global MODEL, MODEL_NAME
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True, help="Model repo id or local path")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8123)
    args = ap.parse_args()

    from mlx_audio.tts.utils import load_model

    print(f"loading TTS model (once): {args.model} ...", flush=True)
    t = time.time()
    MODEL = load_model(model_path=args.model)
    MODEL_NAME = args.model
    print(f"model resident after {time.time() - t:.1f}s — serving on "
          f"http://{args.host}:{args.port}/  (single-threaded, main-thread inference)",
          flush=True)

    HTTPServer((args.host, args.port), Handler).serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
