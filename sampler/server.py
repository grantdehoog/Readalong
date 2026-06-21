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

import atexit
import json
import mimetypes
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import urllib.request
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

VOICELAB = ROOT / "out" / "sampler" / "voicelab"
VL_CAND = VOICELAB / "candidates"    # transient design candidates (pre-save)
VL_CLONE = VOICELAB / "clones"       # Studio narration takes
VL_LIB = VOICELAB / "library"        # saved voices: clips + voices.json index
VL_INDEX = VL_LIB / "voices.json"

UPLOADS.mkdir(parents=True, exist_ok=True)
JOBS.mkdir(parents=True, exist_ok=True)
for _d in (VOICELAB, VL_CAND, VL_CLONE, VL_LIB):
    _d.mkdir(parents=True, exist_ok=True)

# Models the Designer can create voices with (description -> voice).
DESIGN_MODELS = [
    {"id": "voicedesign", "name": "Qwen3-TTS 1.7B VoiceDesign",
     "blurb": "Describe a narrator; the model designs the voice. Best quality."},
]

# Resident MLX inference server (scripts/tts_server.py) backing the Voice Designer.
INFER_PORT = int(os.environ.get("INFER_PORT", "8123"))
INFER_URL = f"http://127.0.0.1:{INFER_PORT}"
BASE_VOICE = "warm mature literary audiobook narrator, restrained, reflective, clear"
_infer_proc: subprocess.Popen | None = None
# ThreadingHTTPServer runs each request on its own thread, so the spawn check
# below is a read-modify-write on the shared _infer_proc and must be serialized
# or concurrent first-hits can each fork a duplicate inference server.
_infer_lock = threading.Lock()

# Make `readalong` importable for in-process text extraction and ensure the
# subprocess CLI resolves the same package.
if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

PORT = int(os.environ.get("PORT", "8765"))

# Cap any single request body so a runaway/hostile upload can't exhaust memory
# (every body is read fully into RAM). 64 MiB comfortably fits a long voice clip.
MAX_BODY_BYTES = int(os.environ.get("SAMPLER_MAX_BODY", str(64 * 1024 * 1024)))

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

    # Clamp to a sane window so a hostile/garbage value can't drive the
    # sentence-boundary math below into negative slices (or huge allocations).
    max_chars = max(1, min(int(max_chars), 100_000))
    text = normalize_text(read_input(doc_path, page_start=page_start, page_end=page_end))
    full_chars = len(text)
    excerpt = text[:max_chars]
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


# --- Voice Designer: candidates + cloning (via resident inference server) -----

def _infer_up() -> bool:
    try:
        urllib.request.urlopen(INFER_URL + "/health", timeout=2)
        return True
    except Exception:
        return False


def spawn_inference_server() -> None:
    """Start scripts/tts_server.py (resident MLX models) if not already up."""
    global _infer_proc
    # Serialize the check-and-spawn: without this, two concurrent requests that
    # both see the server down would each fork a separate inference process.
    with _infer_lock:
        if _infer_up():
            return
        if _infer_proc is None or _infer_proc.poll() is not None:
            env = dict(os.environ)
            env["PYTHONPATH"] = str(SRC) + (os.pathsep + env["PYTHONPATH"] if env.get("PYTHONPATH") else "")
            log = open(VOICELAB / "_infer_server.log", "a")
            _infer_proc = subprocess.Popen(
                [sys.executable, str(ROOT / "scripts" / "tts_server.py"), "--port", str(INFER_PORT)],
                cwd=str(ROOT), env=env, stdout=log, stderr=subprocess.STDOUT,
            )


def ensure_inference_server(timeout: int = 90) -> bool:
    spawn_inference_server()
    for _ in range(timeout):
        if _infer_up():
            return True
        if _infer_proc and _infer_proc.poll() is not None:
            return False
        time.sleep(1)
    return False


@atexit.register
def _stop_inference():
    if _infer_proc and _infer_proc.poll() is None:
        _infer_proc.terminate()


def infer_speak(model_key: str, text: str, *, timeout: int = 600, **kw) -> bytes:
    """POST to the resident inference server; return WAV bytes (raises on error)."""
    body = json.dumps({"model": model_key, "input": text, "response_format": "wav", **kw}).encode()
    req = urllib.request.Request(INFER_URL + "/v1/audio/speech", data=body,
                                 headers={"Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.read()
    except urllib.error.HTTPError as e:
        raise RuntimeError(e.read().decode()[:300]) from e


def voicelab_config() -> dict:
    """Designer availability + defaults (the voice *library* is fetched separately)."""
    have = _have_module("mlx_audio")
    vd = (ROOT / "hf_models/mlx-community__Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16").exists()
    cl = (ROOT / "hf_models/Qwen__Qwen3-TTS-12Hz-0.6B-Base").exists()
    available = have and vd and cl
    reason = "" if available else "Needs mlx_audio + the VoiceDesign 1.7B and 0.6B Base models."
    og = VOICELAB / "og_candidates" / "_text.txt"
    sample = og.read_text().strip() if og.exists() else "The Salinas Valley is in Northern California."
    return {"available": available, "reason": reason, "design_models": DESIGN_MODELS,
            "base_voice": BASE_VOICE, "sample_text": sample}


# --- Voice library (persistent, with provenance) -----------------------------

# Guards the read-modify-write of voices.json across server threads. Every
# save/upload/rename/delete loads the index, mutates it, and writes it back;
# without serialization concurrent writers lose each other's updates and a
# reader can observe a half-written file. Held only around the in-memory
# critical section + the (fast, atomic) replace, never across subprocess/HTTP.
_VOICES_LOCK = threading.RLock()


def load_voices() -> list[dict]:
    if VL_INDEX.exists():
        try:
            return json.loads(VL_INDEX.read_text())
        except Exception:
            return []
    return []


def write_voices(voices: list[dict]) -> None:
    # Write to a temp file in the same dir, then os.replace() so readers always
    # see either the old or the new index in full — never a truncated write.
    tmp = VL_INDEX.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(voices, indent=2) + "\n")
    os.replace(tmp, VL_INDEX)


def voice_public(v: dict) -> dict:
    """Shape a stored voice for the API (adds a clip URL)."""
    return {**v, "clip_url": f"/api/vl-audio?path=library/{v['clip']}"}


def seed_voices() -> None:
    """One-time: import the 3 pre-generated OG candidates as saved library voices."""
    if load_voices():
        return
    og_dir = VOICELAB / "og_candidates"
    og_text = (og_dir / "_text.txt").read_text().strip() if (og_dir / "_text.txt").exists() else ""
    voices = []
    for p in sorted(og_dir.glob("og_*.wav")):
        vid = uuid.uuid4().hex[:10]
        shutil.copyfile(p, VL_LIB / f"{vid}.wav")
        voices.append({
            "id": vid, "name": f"OG narrator {p.stem.split('_')[-1]}",
            "source": "designed", "model": "voicedesign", "prompt": BASE_VOICE,
            "ref_text": og_text, "clip": f"{vid}.wav",
            "created": time.strftime("%Y-%m-%d %H:%M:%S"),
        })
    if voices:
        write_voices(voices)


# --- HTTP handler ------------------------------------------------------------

class BodyTooLarge(Exception):
    """Raised when a request body exceeds MAX_BODY_BYTES."""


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
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except (TypeError, ValueError):
            length = 0
        if length <= 0:
            return b""
        if length > MAX_BODY_BYTES:
            # Drain (bounded) so the socket stays consistent, then signal too-large.
            raise BodyTooLarge(length)
        return self.rfile.read(length)

    def _guard(self, fn):
        """Run a route handler, turning bad input / oversize / unexpected errors
        into clean JSON responses instead of leaking a traceback or breaking the
        socket. Handlers that already replied won't be double-sent (the guards
        below only fire when the handler raised before writing)."""
        try:
            fn()
        except BodyTooLarge:
            self._send_json({"error": "request body too large"}, 413)
        except (ValueError, KeyError, TypeError) as exc:
            # Malformed query/JSON params (bad int/float, missing fields, …).
            self._send_json({"error": f"bad request: {exc}"}, 400)
        except BrokenPipeError:
            pass  # client hung up mid-response; nothing useful to send.
        except Exception:  # noqa: BLE001 — last-resort guard, don't leak internals
            import traceback
            sys.stderr.write(traceback.format_exc())
            self._send_json({"error": "internal error"}, 500)

    # -- routing --
    def do_GET(self):
        parsed = urlparse(self.path)
        route = parsed.path
        query = parse_qs(parsed.query)

        self._guard(lambda: self._route_get(route, query))

    def _route_get(self, route, query):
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
        if route == "/api/vl-audio":
            self._handle_vl_audio(query)
            return
        if route == "/api/voices":
            self._send_json({"voices": [voice_public(v) for v in load_voices()]})
            return
        self._send_json({"error": "not found"}, 404)

    def do_POST(self):
        parsed = urlparse(self.path)
        route = parsed.path
        query = parse_qs(parsed.query)
        routes = {
            "/api/upload": lambda: self._handle_upload(query),
            "/api/sample": self._handle_sample,
            "/api/voices/generate": self._handle_voices_generate,
            "/api/voices/save": self._handle_voices_save,
            "/api/voices/upload": lambda: self._handle_voices_upload(query),
            "/api/voices/delete": self._handle_voices_delete,
            "/api/voices/rename": self._handle_voices_rename,
            "/api/narrate": self._handle_narrate,
        }
        handler = routes.get(route)
        if handler:
            self._guard(handler)
        else:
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
        self._send_json({"models": models, "presets": PRESETS, "voicelab": voicelab_config()})

    def _handle_vl_audio(self, query):
        rel = query.get("path", [""])[0]
        if not rel or ".." in rel:
            self._send_json({"error": "bad request"}, 400)
            return
        target = (VOICELAB / rel).resolve()
        if not target.is_relative_to(VOICELAB.resolve()):
            self._send_json({"error": "forbidden"}, 403)
            return
        self._send_file(target, "audio/wav")

    def _body_json(self):
        try:
            return json.loads(self._read_body() or b"{}")
        except json.JSONDecodeError:
            self._send_json({"error": "invalid JSON"}, 400)
            return None

    def _handle_voices_generate(self):
        """Design stage: render N candidate voices from a description (not yet saved)."""
        payload = self._body_json()
        if payload is None:
            return
        model = payload.get("model") or "voicedesign"
        prompt = (payload.get("prompt") or BASE_VOICE).strip()
        text = (payload.get("text") or "").strip()[:1500]
        n = max(1, min(6, int(payload.get("n", 3) or 3)))
        # Lower temperature = the voice sticks closer to the description / steadier.
        temperature = max(0.1, min(1.0, float(payload.get("temperature", 0.5) or 0.5)))
        if not text:
            self._send_json({"error": "sample text required"}, 400)
            return
        if not ensure_inference_server():
            self._send_json({"error": "inference server did not start (see voicelab/_infer_server.log)"}, 503)
            return
        job = uuid.uuid4().hex[:8]
        (VL_CAND / job).mkdir(parents=True, exist_ok=True)
        cands = []
        for k in range(1, n + 1):
            try:
                audio = infer_speak(model, text, instruct=prompt, speed=0.92,
                                    max_tokens=2200, temperature=temperature)
            except Exception as exc:
                self._send_json({"error": f"candidate {k} failed: {exc}"}, 502)
                return
            (VL_CAND / job / f"cand_{k}.wav").write_bytes(audio)
            cid = f"candidates/{job}/cand_{k}"
            cands.append({"candidate_id": cid, "url": f"/api/vl-audio?path={cid}.wav",
                          "model": model, "prompt": prompt, "ref_text": text, "label": f"Take {k}"})
        self._send_json({"ok": True, "candidates": cands})

    def _handle_voices_save(self):
        """Persist a chosen design candidate into the library, with provenance."""
        payload = self._body_json()
        if payload is None:
            return
        name = (payload.get("name") or "").strip()[:80]
        candidate_id = (payload.get("candidate_id") or "").strip()
        ref_text = (payload.get("ref_text") or "").strip()
        if not (name and candidate_id and ref_text):
            self._send_json({"error": "name, candidate_id and ref_text required"}, 400)
            return
        if ".." in candidate_id:
            self._send_json({"error": "bad candidate_id"}, 400)
            return
        src = (VOICELAB / (candidate_id + ".wav")).resolve()
        if not src.is_relative_to(VOICELAB.resolve()) or not src.exists():
            self._send_json({"error": "candidate clip not found (regenerate and try again)"}, 404)
            return
        vid = uuid.uuid4().hex[:10]
        shutil.copyfile(src, VL_LIB / f"{vid}.wav")
        voice = {"id": vid, "name": name, "source": "designed",
                 "model": payload.get("model") or "voicedesign",
                 "prompt": (payload.get("prompt") or "").strip(),
                 "ref_text": ref_text, "clip": f"{vid}.wav",
                 "created": time.strftime("%Y-%m-%d %H:%M:%S")}
        with _VOICES_LOCK:
            voices = load_voices()
            voices.append(voice)
            write_voices(voices)
        self._send_json({"ok": True, "voice": voice_public(voice)})

    def _handle_voices_upload(self, query):
        """Save the user's own audio clip as a reference voice."""
        name = (query.get("name", [""])[0] or "").strip()[:80]
        ref_text = (query.get("ref_text", [""])[0] or "").strip()
        fname = (query.get("filename", ["voice.wav"])[0] or "voice.wav").lower()
        data = self._read_body()
        if not (name and ref_text):
            self._send_json({"error": "name and ref_text (a transcript of the clip) are required"}, 400)
            return
        if not data:
            self._send_json({"error": "empty audio upload"}, 400)
            return
        ext = next((e for e in (".wav", ".flac", ".ogg", ".mp3", ".m4a") if fname.endswith(e)), ".wav")
        vid = uuid.uuid4().hex[:10]
        (VL_LIB / f"{vid}{ext}").write_bytes(data)
        voice = {"id": vid, "name": name, "source": "uploaded", "model": "upload",
                 "prompt": "", "ref_text": ref_text, "clip": f"{vid}{ext}",
                 "created": time.strftime("%Y-%m-%d %H:%M:%S")}
        with _VOICES_LOCK:
            voices = load_voices()
            voices.append(voice)
            write_voices(voices)
        self._send_json({"ok": True, "voice": voice_public(voice)})

    def _handle_voices_rename(self):
        payload = self._body_json()
        if payload is None:
            return
        vid = payload.get("id")
        name = (payload.get("name") or "").strip()[:80]
        with _VOICES_LOCK:
            voices = load_voices()
            v = next((x for x in voices if x.get("id") == vid), None)
            if not v or not name:
                self._send_json({"error": "voice not found or empty name"}, 400)
                return
            v["name"] = name
            write_voices(voices)
        self._send_json({"ok": True, "voice": voice_public(v)})

    def _handle_voices_delete(self):
        payload = self._body_json()
        if payload is None:
            return
        vid = payload.get("id")
        with _VOICES_LOCK:
            voices = load_voices()
            v = next((x for x in voices if x.get("id") == vid), None)
            if not v:
                self._send_json({"error": "voice not found"}, 404)
                return
            clip = v.get("clip")
            if clip:
                # Defensive: only unlink inside the library dir, never follow a
                # malformed/hand-edited clip path out of it.
                target = (VL_LIB / clip).resolve()
                if target.is_relative_to(VL_LIB.resolve()):
                    target.unlink(missing_ok=True)
            write_voices([x for x in voices if x.get("id") != vid])
        self._send_json({"ok": True})

    def _handle_narrate(self):
        """Studio: narrate text in a saved voice (clone its reference clip)."""
        payload = self._body_json()
        if payload is None:
            return
        vid = payload.get("voice_id")
        text = (payload.get("text") or "").strip()[:4000]
        v = next((x for x in load_voices() if x.get("id") == vid), None)
        if not v:
            self._send_json({"error": "voice not found"}, 404)
            return
        if not text:
            self._send_json({"error": "text required"}, 400)
            return
        if not v.get("ref_text") or not v.get("clip"):
            self._send_json({"error": "this voice has no transcript; cloning needs one"}, 400)
            return
        ref_path = VL_LIB / v["clip"]
        if not ref_path.exists():
            self._send_json({"error": "voice clip missing"}, 404)
            return
        if not ensure_inference_server():
            self._send_json({"error": "inference server did not start"}, 503)
            return
        try:
            audio = infer_speak("clone06", text, ref_audio=str(ref_path), ref_text=v["ref_text"],
                                speed=0.92, max_tokens=2400)
        except Exception as exc:
            self._send_json({"error": f"narration failed: {exc}"}, 502)
            return
        out_name = uuid.uuid4().hex[:10] + ".wav"
        (VL_CLONE / out_name).write_bytes(audio)
        self._send_json({"ok": True, "url": f"/api/vl-audio?path=clones/{out_name}",
                         "voice": v["name"]})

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
        if (not job or not fname or "/" in job or "/" in fname
                or ".." in job or ".." in fname):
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
    seed_voices()   # import the 3 OG candidates as initial library voices (first run only)
    # Kick off the resident inference server so the Voice Designer is warm.
    spawn_inference_server()
    print(f"  inference server: {INFER_URL} (voice designer + narrate)")
    print(f"  voices library: {len(load_voices())} saved")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nbye")


if __name__ == "__main__":
    main()
