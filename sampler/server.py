#!/usr/bin/env python3
"""Readalong Voice Lab — a tiny localhost app for sampling TTS voices/models.

Upload a PDF (or text file), pick a model and one or more voices, and render a
short sample of *your* text so you can compare narrators side by side. Every
render shells out to the real `readalong` CLI (`python -m readalong sample`), so
what you hear here is exactly what the pipeline produces.

Stdlib only — no extra dependencies. Launch with the project venv so it can
import `readalong` and resolve the CLI:

    .venv314/bin/python sampler/server.py
    # then open http://127.0.0.1:8765/
"""

from __future__ import annotations

import json
import mimetypes
import os
import re
import shutil
import subprocess
import sys
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

# --- Paths -------------------------------------------------------------------

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent                      # repo root (Desktop/models)
STATIC = HERE / "static"
UPLOADS = HERE / "uploads"
JOBS = ROOT / "out" / "sampler" / "jobs"
HF_MODELS = ROOT / "hf_models"
SRC = ROOT / "src"

UPLOADS.mkdir(parents=True, exist_ok=True)
JOBS.mkdir(parents=True, exist_ok=True)

# Make `readalong` importable for in-process text extraction and ensure the
# subprocess CLI resolves the same package.
if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

PORT = int(os.environ.get("PORT", "8765"))

# --- Model catalog -----------------------------------------------------------
# Each model maps a friendly card in the UI to a concrete `readalong` backend.
# `voice_kind` tells the UI how to label/collect voices:
#   named        -> short voice id (Kokoro af_heart, Qwen Chelsie)
#   description  -> a free-text voice *design* prompt (Qwen VoiceDesign)
#   label        -> arbitrary label, audio is just a debug tone
# `voice_flag` is the mlx_audio flag the voice string is passed through.

_QWEN_TEMPLATE = (
    "mlx_audio.tts.generate --model {model} {voice_flag} {voice} --speed {speed} "
    "--output_path {output_dir} --file_prefix {output_stem} --audio_format wav "
    "--max_tokens {max_tokens} < {input}"
)

MODELS = [
    {
        "id": "debug",
        "name": "Debug tones",
        "blurb": "Dependency-free sine tones. Instant — use it to try the UI without loading a model.",
        "backend": "debug",
        "voice_kind": "label",
        "voices": ["tone-a", "tone-b", "tone-c"],
        "model_path": "",
        "voice_flag": "",
    },
    {
        "id": "qwen06",
        "name": "Qwen3-TTS 0.6B",
        "blurb": "Small Apache Qwen3-TTS with named preset voices. Fast local baseline via MLX.",
        "backend": "command",
        "voice_kind": "named",
        "voices": ["Chelsie", "Ethan", "Vivian"],
        "model_path": "hf_models/Qwen__Qwen3-TTS-12Hz-0.6B-Base",
        "voice_flag": "--voice",
        "requires_module": "mlx_audio",
    },
    {
        "id": "qwen17vd",
        "name": "Qwen3-TTS 1.7B VoiceDesign",
        "blurb": "Recommended quality target. Describe the narrator in words and the model designs the voice.",
        "backend": "command",
        "voice_kind": "description",
        "voices": [
            "warm mature literary audiobook narrator, restrained, reflective, clear",
            "calm low expressive narrator, soft pacing",
            "clear bright read-along narrator, friendly",
        ],
        "model_path": "hf_models/mlx-community__Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16",
        "voice_flag": "--instruct",
        "requires_module": "mlx_audio",
    },
    {
        "id": "kokoro",
        "name": "Kokoro 82M",
        "blurb": "Fast permissive narration with many named voices. Needs: pip install kokoro.",
        "backend": "kokoro",
        "voice_kind": "named",
        "voices": ["af_heart", "af_bella", "am_adam", "bf_emma", "bm_george"],
        "model_path": "",
        "voice_flag": "",
        "requires_module": "kokoro",
    },
]

PRESETS = [
    {"id": "audiobook", "name": "Audiobook", "blurb": "Warm, clear, restrained (0.92x)"},
    {"id": "calm", "name": "Calm", "blurb": "Soft pacing, low intensity (0.86x)"},
    {"id": "expressive", "name": "Expressive", "blurb": "Moderately expressive (0.96x)"},
]


def _have_module(name: str) -> bool:
    import importlib.util

    try:
        return importlib.util.find_spec(name) is not None
    except (ImportError, ValueError):
        return False


def model_availability(model: dict) -> dict:
    """Return {available: bool, reason: str} for a model card."""
    req = model.get("requires_module")
    if req and not _have_module(req):
        return {"available": False, "reason": f"Python module '{req}' not installed"}
    if model["model_path"]:
        if not (ROOT / model["model_path"]).exists():
            return {"available": False, "reason": f"Model not downloaded: {model['model_path']}"}
    return {"available": True, "reason": ""}


# --- Text extraction ---------------------------------------------------------

def extract_excerpt(doc_path: Path, page_start: int, page_end: int, max_chars: int) -> dict:
    from readalong.textio import normalize_text, read_input

    text = normalize_text(read_input(doc_path, page_start=page_start, page_end=page_end))
    full_chars = len(text)
    excerpt = text[: max(1, max_chars)]
    if len(text) > max_chars:
        # Back up to the last sentence boundary so samples end cleanly.
        window = excerpt[int(max_chars * 0.5):]
        m = list(re.finditer(r"[.!?][\"')\]]?\s", window))
        if m:
            cut = int(max_chars * 0.5) + m[-1].end()
            excerpt = excerpt[:cut]
    return {"excerpt": excerpt.strip(), "full_chars": full_chars}


def pdf_page_count(doc_path: Path) -> int:
    if doc_path.suffix.lower() != ".pdf":
        return 0
    try:
        from pypdf import PdfReader

        return len(PdfReader(str(doc_path)).pages)
    except Exception:
        return 0


# --- Sampling (drives the real CLI) ------------------------------------------

def run_sample(model: dict, voice: str, text: str, preset: str, speed: float) -> dict:
    """Render one (model, voice) sample via `python -m readalong sample`."""
    avail = model_availability(model)
    if not avail["available"]:
        return {"ok": False, "error": avail["reason"]}

    job_id = uuid.uuid4().hex[:10]
    job_dir = JOBS / job_id
    job_dir.mkdir(parents=True, exist_ok=True)

    argv = [
        sys.executable, "-m", "readalong", "sample",
        "--out", str(job_dir),
        "--tts-backend", model["backend"],
        "--voices", voice,
        "--preset", preset,
        "--text", text,
    ]
    if speed and speed > 0:
        argv += ["--speed", str(speed)]
    if model["backend"] == "command":
        template = _QWEN_TEMPLATE.replace("{voice_flag}", model["voice_flag"])
        argv += [
            "--tts-model-path", model["model_path"],
            "--tts-command", template,
        ]

    env = dict(os.environ)
    env["PYTHONPATH"] = str(SRC) + (os.pathsep + env["PYTHONPATH"] if env.get("PYTHONPATH") else "")
    # Launching `.venv/bin/python` directly (vs. activating) leaves the venv's bin dir off
    # PATH, so console scripts the command backend shells out to (e.g. mlx_audio.tts.generate)
    # aren't found. Put the running interpreter's bin dir first.
    bin_dir = str(Path(sys.executable).parent)
    env["PATH"] = bin_dir + os.pathsep + env.get("PATH", "")

    try:
        proc = subprocess.run(
            argv, cwd=str(ROOT), env=env,
            capture_output=True, text=True, timeout=900,
        )
    except subprocess.TimeoutExpired:
        shutil.rmtree(job_dir, ignore_errors=True)
        return {"ok": False, "error": "render timed out (>15 min)"}

    if proc.returncode != 0:
        tail = (proc.stderr or proc.stdout or "").strip().splitlines()[-6:]
        shutil.rmtree(job_dir, ignore_errors=True)
        return {"ok": False, "error": "\n".join(tail) or f"exit {proc.returncode}"}

    manifest_path = job_dir / "manifest.json"
    if not manifest_path.exists():
        return {"ok": False, "error": "no manifest produced"}
    manifest = json.loads(manifest_path.read_text())
    if not manifest:
        return {"ok": False, "error": "empty manifest"}
    item = manifest[0]
    wav_name = Path(item["wav"]).name
    analysis = item.get("audio_analysis", {})
    return {
        "ok": True,
        "job": job_id,
        "audio_url": f"/api/audio?job={job_id}&file={wav_name}",
        "duration": item.get("duration_seconds"),
        "warnings": item.get("warnings", []),
        "silent_ratio": analysis.get("silent_ratio"),
        "stdout_tail": (proc.stdout or "").strip().splitlines()[-3:],
    }


# --- HTTP handler ------------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    server_version = "ReadalongVoiceLab/0.1"

    def log_message(self, fmt, *args):  # quieter console
        sys.stderr.write("  %s\n" % (fmt % args))

    # -- helpers --
    def _send_json(self, obj, status=200):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _send_file(self, path: Path, content_type: str | None = None):
        if not path.exists() or not path.is_file():
            self._send_json({"error": "not found"}, 404)
            return
        ctype = content_type or mimetypes.guess_type(str(path))[0] or "application/octet-stream"
        data = path.read_bytes()
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _read_body(self) -> bytes:
        length = int(self.headers.get("Content-Length", "0"))
        return self.rfile.read(length) if length else b""

    # -- routing --
    def do_GET(self):
        parsed = urlparse(self.path)
        route = parsed.path
        query = parse_qs(parsed.query)

        if route == "/" or route == "/index.html":
            self._send_file(STATIC / "index.html", "text/html; charset=utf-8")
            return
        if route.startswith("/static/"):
            rel = route[len("/static/"):]
            target = (STATIC / rel).resolve()
            if STATIC.resolve() not in target.parents:
                self._send_json({"error": "forbidden"}, 403)
                return
            self._send_file(target)
            return
        if route == "/api/config":
            self._handle_config()
            return
        if route == "/api/excerpt":
            self._handle_excerpt(query)
            return
        if route == "/api/audio":
            self._handle_audio(query)
            return
        self._send_json({"error": "not found"}, 404)

    def do_POST(self):
        parsed = urlparse(self.path)
        route = parsed.path
        query = parse_qs(parsed.query)
        if route == "/api/upload":
            self._handle_upload(query)
            return
        if route == "/api/sample":
            self._handle_sample()
            return
        self._send_json({"error": "not found"}, 404)

    # -- endpoints --
    def _handle_config(self):
        models = []
        for m in MODELS:
            avail = model_availability(m)
            models.append({
                "id": m["id"], "name": m["name"], "blurb": m["blurb"],
                "voice_kind": m["voice_kind"], "voices": m["voices"],
                "available": avail["available"], "reason": avail["reason"],
            })
        self._send_json({"models": models, "presets": PRESETS})

    def _handle_upload(self, query):
        name = (query.get("name", ["document.pdf"])[0]) or "document.pdf"
        data = self._read_body()
        if not data:
            self._send_json({"error": "empty upload"}, 400)
            return
        suffix = ".pdf" if name.lower().endswith(".pdf") else (
            ".txt" if name.lower().endswith((".txt", ".md")) else ".pdf")
        doc_id = uuid.uuid4().hex[:10]
        doc_path = UPLOADS / f"{doc_id}{suffix}"
        doc_path.write_bytes(data)
        pages = pdf_page_count(doc_path)
        # Auto-pick a starting excerpt: first few pages (or whole text file).
        page_end = min(pages, 6) if pages else 0
        try:
            ex = extract_excerpt(doc_path, page_start=1 if pages else 0,
                                 page_end=page_end, max_chars=700)
        except Exception as exc:
            self._send_json({"error": f"extract failed: {exc}"}, 500)
            return
        self._send_json({
            "doc_id": doc_id, "name": name, "pages": pages,
            "excerpt": ex["excerpt"], "full_chars": ex["full_chars"],
        })

    def _handle_excerpt(self, query):
        doc_id = query.get("doc_id", [""])[0]
        matches = list(UPLOADS.glob(f"{doc_id}.*")) if doc_id else []
        if not matches:
            self._send_json({"error": "unknown doc_id"}, 404)
            return
        page_start = int(query.get("page_start", ["0"])[0] or 0)
        page_end = int(query.get("page_end", ["0"])[0] or 0)
        max_chars = int(query.get("max_chars", ["700"])[0] or 700)
        try:
            ex = extract_excerpt(matches[0], page_start=page_start,
                                 page_end=page_end, max_chars=max_chars)
        except Exception as exc:
            self._send_json({"error": f"extract failed: {exc}"}, 500)
            return
        self._send_json(ex)

    def _handle_audio(self, query):
        job = query.get("job", [""])[0]
        fname = query.get("file", [""])[0]
        if not job or not fname or "/" in job or "/" in fname or ".." in fname:
            self._send_json({"error": "bad request"}, 400)
            return
        target = (JOBS / job / "audio" / fname).resolve()
        if JOBS.resolve() not in target.parents and JOBS.resolve() != target.parent.parent:
            self._send_json({"error": "forbidden"}, 403)
            return
        self._send_file(target, "audio/wav")

    def _handle_sample(self):
        try:
            payload = json.loads(self._read_body() or b"{}")
        except json.JSONDecodeError:
            self._send_json({"error": "invalid JSON"}, 400)
            return
        model_id = payload.get("model")
        voice = (payload.get("voice") or "").strip()
        text = (payload.get("text") or "").strip()
        preset = payload.get("preset", "audiobook")
        speed = float(payload.get("speed", 0) or 0)
        model = next((m for m in MODELS if m["id"] == model_id), None)
        if not model:
            self._send_json({"error": "unknown model"}, 400)
            return
        if not voice:
            self._send_json({"error": "voice required"}, 400)
            return
        if not text:
            self._send_json({"error": "text required"}, 400)
            return
        # Keep samples short and argv-safe.
        text = text[:4000]
        result = run_sample(model, voice, text, preset, speed)
        self._send_json(result, 200 if result.get("ok") else 502)


def main():
    mimetypes.add_type("audio/wav", ".wav")
    httpd = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"Readalong Voice Lab → http://127.0.0.1:{PORT}/")
    print(f"  CLI: {sys.executable} -m readalong")
    print(f"  jobs: {JOBS}")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nbye")


if __name__ == "__main__":
    main()
