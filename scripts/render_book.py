#!/usr/bin/env python3
"""Render a book chapter-by-chapter with the LLM-judge pipeline.

Per chapter it calls `readalong narrate`, which:
  1. asks the LLM judge (resident mlx_lm.server) to split the chapter into clean,
     model-tagged, paragraph-sized chunks (it decides the boundaries),
  2. narrates each chunk on the resident TTS server (model loaded ONCE),
  3. writes per-chunk audio + manifest + paragraph-level sync.json + book.wav.

The two model servers stay resident for the whole run (no per-segment reload).
This driver starts them if they aren't already up, streams live progress, writes
status.json, and is resumable (finished chapters are skipped).

    .venv314/bin/python scripts/render_book.py [START END]   # default 1 5
"""

from __future__ import annotations

import atexit
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))

from readalong.package import assemble_package, discover_chapter_dirs  # noqa: E402
from readalong.textio import normalize_text, read_input  # noqa: E402

# --- Config ------------------------------------------------------------------
PDF = ROOT / "books" / "East Of Eden.pdf"
OUT = ROOT / "out" / "east-of-eden" / "full"
LOG = OUT / "render.log"
STATUS = OUT / "status.json"

VOICE_PROFILE = "qwen-voicedesign"
TTS_MODEL = "hf_models/mlx-community__Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16"
LLM_MODEL = "hf_models/mlx-community__Qwen3.5-4B-MLX-4bit"
TTS_PORT = 8123
LLM_PORT = 8080
PY = sys.executable
ENV = {**os.environ,
       "PYTHONPATH": str(ROOT / "src") + os.pathsep + os.environ.get("PYTHONPATH", ""),
       "PATH": str(Path(PY).parent) + os.pathsep + os.environ.get("PATH", ""),
       "PYTHONUNBUFFERED": "1"}

_log_fh = None
_started_procs: list[subprocess.Popen] = []


def log(msg: str) -> None:
    line = f"{time.strftime('%H:%M:%S')} {msg}"
    print(line, flush=True)
    if _log_fh:
        _log_fh.write(line + "\n"); _log_fh.flush()


def fmt(seconds: float) -> str:
    s = int(max(0, seconds)); h, m = s // 3600, (s % 3600) // 60
    return f"{h}h{m:02d}m" if h else f"{m}m{s % 60:02d}s"


def _up(url: str) -> bool:
    try:
        urllib.request.urlopen(url, timeout=2); return True
    except Exception:
        return False


def ensure_server(name: str, health_url: str, cmd: list[str], log_path: Path, ready_timeout=180) -> None:
    if _up(health_url):
        log(f"{name}: already running")
        return
    log(f"{name}: starting ...")
    fh = open(log_path, "w")
    proc = subprocess.Popen(cmd, cwd=str(ROOT), env=ENV, stdout=fh, stderr=subprocess.STDOUT)
    _started_procs.append(proc)
    for _ in range(ready_timeout):
        if _up(health_url):
            log(f"{name}: ready (pid {proc.pid})")
            return
        if proc.poll() is not None:
            raise RuntimeError(f"{name} exited early; see {log_path}")
        time.sleep(1)
    raise RuntimeError(f"{name} not ready after {ready_timeout}s; see {log_path}")


@atexit.register
def _cleanup():
    for p in _started_procs:
        p.terminate()


def extract_chapters() -> list[tuple[int, str, str]]:
    from readalong.chunking import _split_by_chapter
    text = normalize_text(read_input(PDF))
    out = []
    for title, body in _split_by_chapter(text):
        if not title.lower().startswith("chapter") or len(body) <= 200:
            continue
        m = re.search(r"\d+", title)
        out.append((int(m.group()) if m else len(out) + 1, title, body))
    return out


def is_done(d: Path) -> bool:
    return (d / "sync.json").exists() and (d / "book.wav").exists()


def parse_range(argv: list[str], default_start: int = 1, default_end: int = 5) -> tuple[int, int]:
    """Parse the optional ``[START END]`` chapter range from argv (argv[0] is the program).

    Raises ``SystemExit`` with a clear message on a non-integer argument or an inverted
    range, rather than letting ``int(...)`` blow up with a bare ``ValueError`` traceback.
    """
    try:
        start = int(argv[1]) if len(argv) > 1 else default_start
        end = int(argv[2]) if len(argv) > 2 else default_end
    except ValueError:
        raise SystemExit(f"usage: render_book.py [START END]  (integers); got {argv[1:3]}")
    if start > end:
        raise SystemExit(f"START ({start}) must be <= END ({end})")
    return start, end


def main() -> int:
    global _log_fh
    start, end = parse_range(sys.argv)

    OUT.mkdir(parents=True, exist_ok=True)
    _log_fh = open(LOG, "a", encoding="utf-8")

    log("=" * 64)
    log(f"East of Eden — chapters {start}-{end}  ·  LLM-judge paragraph pipeline")

    # Resident model servers (started if not already up).
    ensure_server("LLM judge (mlx_lm 4B)", f"http://127.0.0.1:{LLM_PORT}/v1/models",
                  [PY, "-m", "mlx_lm", "server", "--model", LLM_MODEL,
                   "--host", "127.0.0.1", "--port", str(LLM_PORT)],
                  OUT / "_llm_server.log")
    ensure_server("TTS (mlx 1.7B VoiceDesign)", f"http://127.0.0.1:{TTS_PORT}/health",
                  [PY, str(ROOT / "scripts" / "tts_server.py"),
                   "--model", TTS_MODEL, "--port", str(TTS_PORT)],
                  OUT / "_tts_server.log")
    llm_id = json.load(urllib.request.urlopen(f"http://127.0.0.1:{LLM_PORT}/v1/models"))["data"][0]["id"]

    chapters = [c for c in extract_chapters() if start <= c[0] <= end]
    total_chars = sum(len(b) for _, _, b in chapters)
    log(f"{len(chapters)} chapters, {total_chars:,} source chars · voice profile: {VOICE_PROFILE}")

    state = {
        "book": "East of Eden", "pipeline": "llm-judge paragraph chunks",
        "voice_profile": VOICE_PROFILE, "tts_model": TTS_MODEL, "llm_model": LLM_MODEL,
        "started": time.strftime("%Y-%m-%d %H:%M:%S"), "updated": None, "range": [start, end],
        "chapters": [{"n": n, "title": t, "dir": f"ch{n:02d}", "chars": len(b),
                      "status": "pending", "chunks": None, "audio_seconds": None, "wall_seconds": None}
                     for n, t, b in chapters],
    }

    def cstate(n): return next(c for c in state["chapters"] if c["n"] == n)

    def save():
        state["updated"] = time.strftime("%Y-%m-%d %H:%M:%S")
        STATUS.write_text(json.dumps(state, indent=2) + "\n")

    save()
    t0 = time.time()
    chars_done = 0
    for n, title, body in chapters:
        ch_dir = OUT / f"ch{n:02d}"
        cs = cstate(n)
        if is_done(ch_dir):
            cs["status"] = "done"; chars_done += len(body)
            log(f"[ch{n:02d}] already rendered — skipping"); save(); continue

        ch_dir.mkdir(parents=True, exist_ok=True)
        (ch_dir / "_source.txt").write_text(body + "\n", encoding="utf-8")
        cs["status"] = "rendering"; save()
        log(f"[ch{n:02d}] START {title} · {len(body):,} chars · judging + narrating ...")
        t_ch = time.time()

        cmd = [PY, "-u", "-m", "readalong", "narrate", str(ch_dir / "_source.txt"),
               "--out", str(ch_dir), "--voice-profile", VOICE_PROFILE,
               "--speech-url", f"http://127.0.0.1:{TTS_PORT}/v1/audio/speech",
               "--llm", "openai", "--llm-url", f"http://127.0.0.1:{LLM_PORT}/v1/chat/completions",
               "--llm-model", llm_id, "--llm-max-tokens", "3500"]
        proc = subprocess.Popen(cmd, cwd=str(ROOT), env=ENV, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, bufsize=1)
        total_chunks = None
        for raw in proc.stdout:
            line = raw.rstrip("\n")
            mt = re.match(r"narrate (\d+)/(\d+)", line)
            if mt:
                done, total_chunks = int(mt.group(1)), int(mt.group(2))
                cs["chunks"] = total_chunks
                frac = (chars_done + len(body) * done / max(total_chunks, 1))
                elapsed = time.time() - t0
                eta = elapsed / max(frac, 1) * (total_chars - frac)
                if done == 1 or done % 4 == 0 or done == total_chunks:
                    log(f"  [ch{n:02d} {done}/{total_chunks}] book {100*frac/total_chars:.0f}% · "
                        f"{fmt(elapsed)} elapsed · ETA {fmt(eta)}")
                    save()
            elif line.startswith("judge:"):
                log(f"  [ch{n:02d}] {line}")
            elif "warning [" in line or line.strip().startswith("error:"):
                log(f"  [ch{n:02d}] {line.strip()}")
        rc = proc.wait()

        if rc != 0 or not is_done(ch_dir):
            cs["status"] = "failed"; cs["wall_seconds"] = round(time.time() - t_ch)
            log(f"[ch{n:02d}] FAILED (rc={rc}) — continuing"); save(); continue

        manifest = json.loads((ch_dir / "manifest.json").read_text())
        audio_s = round(sum(float(i["duration_seconds"]) for i in manifest), 1)
        cs.update(status="done", chunks=len(manifest), audio_seconds=audio_s,
                  wall_seconds=round(time.time() - t_ch))
        chars_done += len(body)
        log(f"[ch{n:02d}] DONE · {len(manifest)} chunks · {fmt(audio_s)} audio · took {fmt(time.time() - t_ch)}")
        save()

    total_audio = sum(c["audio_seconds"] or 0 for c in state["chapters"])
    state["finished"] = time.strftime("%Y-%m-%d %H:%M:%S"); save()

    # Auto-assemble the self-contained 2-file package over ALL completed chapters.
    done_chapters = discover_chapter_dirs(OUT)
    if done_chapters:
        pkg_dir = OUT.parent / "EastOfEden_readalong"
        assemble_package(done_chapters, pkg_dir,
                         title="East of Eden", author="John Steinbeck",
                         model="Qwen3-TTS 1.7B VoiceDesign",
                         voice="Warm mature literary narrator (per-paragraph delivery)",
                         accent="#65D1FF", audio_name="EastOfEden.wav")
        state["package"] = str(pkg_dir); save()
        log(f"package: {len(done_chapters)} chapters -> {pkg_dir} (EastOfEden.wav + readalong.json)")

    log("=" * 64)
    log(f"FINISHED chapters {start}-{end} in {fmt(time.time() - t0)} · {fmt(total_audio)} audio · {OUT}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
