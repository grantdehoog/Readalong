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
    POST /v1/clean         {text, want_metadata?}  -> cleaned narrative + title/author JSON
`model` is a friendly key (below) or a local path. Cloning triggers when both
`ref_audio` (a local WAV path) and `ref_text` are given.

`/v1/clean` repairs raw text the tvOS app extracts with CoreGraphics (PDFKit is
unavailable on tvOS, so the extraction is lossy): it fixes run-together words, line-break
hyphenation, and ligature glyphs that stand in for dropped quotation marks, and it strips
non-narrative front matter (Gutenberg header/license, title page, imprint, ToC, dedication).
It uses a small local LLM (Qwen3.5-4B-4bit) loaded separately from the TTS models, and runs
several text windows through ONE `mlx_lm.batch_generate` forward pass for parallelism.
"""

from __future__ import annotations

import argparse
import json
import re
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

# The text-cleaning LLM. Small + fast (~1s load, ~90 tok/s on this box), 4-bit so it shares
# the machine with the TTS models without OOM. Loaded LAZILY via its OWN loader (mlx_lm.load,
# which returns (model, tokenizer)) and cached separately from the TTS get_model() cache —
# the two model families have different load APIs and we never want one to evict the other.
LLM_PATH = "hf_models/mlx-community__Qwen3.5-4B-MLX-4bit"
_LLM_CACHE: dict[str, tuple] = {}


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
                 temperature=None, seed=None, audio_format="wav") -> bytes:
    from mlx_audio.tts.generate import generate_audio

    # Seed the RNG before generation when asked. This is what makes a VoiceDesign voice
    # (which is *re-designed* from its description on every call, and so otherwise drifts
    # in timbre/length from one chunk to the next) reproducible: a fixed (description, seed)
    # pins the sampled voice, so every chunk of a book narrates in the SAME designed voice.
    # CustomVoice/Base use a fixed speaker embedding and are already stable; seeding them is
    # harmless (just makes a given render reproducible).
    if seed is not None:
        import mlx.core as mx
        mx.random.seed(int(seed))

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


# ----------------------------------------------------------------------------------------
# /v1/clean — local LLM repair of PDF-extracted text + front-matter stripping.
# ----------------------------------------------------------------------------------------

# Cap one request so a pathological payload can't pin the box for minutes. ~2M chars is a
# very large book (~400k tokens); windowing handles size, this is just a sanity backstop.
CLEAN_MAX_CHARS = 2_000_000
# Target window size in *tokens* (Qwen3.5 BPE). 800–1200 tokens cleans well and keeps each
# batched forward pass bounded; we aim for ~1000 and never split a sentence mid-word.
WIN_TOKENS = 1000
# A small overlap (in sentences) so a sentence straddling a window boundary still cleans with
# its full context; the overlap is de-duplicated when results are stitched back together.
OVERLAP_SENTENCES = 1
# How many windows to push through a single batch_generate call (the "parallelism"). The
# batch generator already micro-batches internally; this just bounds peak memory per call.
BATCH_SIZE = 8

# The ONLY fixer — every repair is the LLM's judgment; there is no deterministic post-pass (the
# model decides what's a broken word vs. a genuine compound, which it does far better than a regex).
# The hyphen rule (rule 2) is stated hard with several examples because a softer wording used to
# leave "work-ing" un-joined; this sharper wording makes the model rejoin line-break hyphens while
# keeping real compounds (self-evident, twenty-one) intact.
CLEAN_SYS = (
    "You repair raw text extracted from a PDF. Fix ONLY mechanical extraction errors and "
    "output the corrected passage verbatim — never summarize, rephrase, translate, comment, "
    "or add anything.\n"
    "Repairs to make:\n"
    "1. Insert a missing space where two words ran together: theriver -> the river; "
    "hasnever -> has never; foodnor -> food nor; him.He -> him. He.\n"
    "2. A word split by a hyphen at a line break must be rejoined into ONE word, deleting the "
    "hyphen: work-ing -> working; aston-ished -> astonished; to-morrow -> tomorrow. (But keep "
    "real hyphens in genuine compounds like self-evident, well-known, twenty-one.)\n"
    "3. Garbled ligature glyphs where the letters 'fi','fl','ffi' actually stand for a "
    'quotation mark the font dropped: details.fiThere -> details. "There; '
    'lips.flfiGood -> lips." "Good.\n'
    "Otherwise keep the original wording, spelling, and punctuation exactly. Output only the "
    "corrected passage, with no preamble."
)

# Front-matter analyzer, run on the FIRST window only. Returns a tiny JSON: title, author, and
# the first few words of the real opening line so we can DROP everything before it (Gutenberg
# header/license, title page, imprint, ToC, dedication, disclaimer).
ANALYZE_SYS = (
    "You are given the opening of a book extracted from a PDF or e-text. It may begin with "
    "front matter that is NOT part of the story: Project Gutenberg headers/license, a title "
    "page, a publisher imprint, a table of contents, a dedication, or a disclaimer.\n"
    "Return ONLY a compact JSON object, nothing else, with exactly these keys:\n"
    '  "title": the book\'s title, or null if unknown.\n'
    '  "author": the author\'s name, or null if unknown.\n'
    '  "narrative_start": the first 6-10 words of the FIRST real sentence of the actual story '
    "(the body/narrative text), copied VERBATIM from the input. If the whole input is already "
    "narrative, use its first 6-10 words.\n"
    "Do not include any front-matter text in narrative_start. Output the JSON only."
)


def get_llm():
    """Lazily load + cache the cleaning LLM. Separate from get_model() (TTS): different load
    API (mlx_lm.load returns (model, tokenizer)) and its own cache so neither evicts the other."""
    if LLM_PATH not in _LLM_CACHE:
        from mlx_lm import load as llm_load
        print(f"loading LLM (once): {LLM_PATH} ...", flush=True)
        t = time.time()
        _LLM_CACHE[LLM_PATH] = llm_load(LLM_PATH)
        print(f"  resident after {time.time() - t:.1f}s", flush=True)
    return _LLM_CACHE[LLM_PATH]


def _chat_prompt(tok, system: str, user: str) -> str:
    """Render a Qwen3 chat prompt with thinking OFF (older tokenizers lack the kwarg)."""
    msgs = [{"role": "system", "content": system}, {"role": "user", "content": user}]
    try:
        return tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False,
                                       enable_thinking=False)
    except TypeError:  # older signature without enable_thinking
        return tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False)


_THINK_RE = re.compile(r"<think>.*?</think>", re.DOTALL)


def _strip_think(text: str) -> str:
    """Qwen3.5 emits an (often empty) <think>…</think> even with thinking off — drop it."""
    return _THINK_RE.sub("", text).strip()


# Sentence-ish splitter: break after . ! ? plus any run of closing quotes/brackets, then space.
# (Python's re needs fixed-width look-behind, so we split on the boundary and re-attach the
# terminator via a capturing group rather than a variable-width look-behind.)
_SENT_RE = re.compile(r"([.!?][\"'”’)\]]*)\s+")


def _split_sentences(text: str) -> list[str]:
    text = text.strip()
    if not text:
        return []
    # Split keeps the terminators (odd capture groups); re-glue each onto its sentence.
    bits = _SENT_RE.split(text)
    out: list[str] = []
    for i in range(0, len(bits), 2):
        chunk = bits[i]
        term = bits[i + 1] if i + 1 < len(bits) else ""
        s = (chunk + term).strip()
        if s:
            out.append(s)
    return out


def _make_windows(text: str, tok) -> list[str]:
    """Pack sentences into ~WIN_TOKENS-token windows on sentence boundaries, with a small
    sentence overlap between consecutive windows so a boundary-straddling sentence still cleans
    in context. Overlap is de-duplicated at stitch time."""
    sents = _split_sentences(text)
    if not sents:
        return []
    windows: list[str] = []
    cur: list[str] = []
    cur_tok = 0
    for s in sents:
        n = len(tok.encode(s))
        # A single monster sentence longer than the window goes in alone (can't split it safely).
        if cur and cur_tok + n > WIN_TOKENS:
            windows.append(" ".join(cur))
            cur = cur[-OVERLAP_SENTENCES:] if OVERLAP_SENTENCES else []
            cur_tok = sum(len(tok.encode(x)) for x in cur)
        cur.append(s)
        cur_tok += n
    if cur:
        windows.append(" ".join(cur))
    return windows


def _dedupe_overlap(prev: str, nxt: str) -> str:
    """Drop a leading chunk of `nxt` that repeats the tail of `prev` (the carried-over overlap
    sentence, possibly lightly reworded). Compare on the first sentence of `nxt`."""
    nxt = nxt.strip()
    if not prev or not nxt:
        return nxt
    first = _split_sentences(nxt)
    if not first:
        return nxt
    head = first[0]
    # Exact tail match is the common case (temp=0 makes the overlap sentence reproduce verbatim).
    if prev.rstrip().endswith(head.rstrip()):
        return nxt[len(head):].lstrip()
    return nxt


def _batched(seq, n):
    for i in range(0, len(seq), n):
        yield seq[i:i + n]


def clean_text(text: str, want_metadata: bool = True) -> dict:
    """Repair extracted text and (optionally) strip front matter + extract title/author.

    Returns the /v1/clean response dict (without render_seconds, which the handler adds)."""
    from mlx_lm import batch_generate
    from mlx_lm.sample_utils import make_sampler

    model, tok = get_llm()
    sampler = make_sampler(temp=0.0)  # deterministic: same input → same repair, stable overlaps

    title = author = None
    removed_frontmatter = ""

    windows = _make_windows(text, tok)
    if not windows:
        return {"clean_text": "", "title": None, "author": None, "removed_frontmatter": ""}

    # --- Pass A: analyze the first window for front matter + title/author (cheap, ~150 tok). ---
    if want_metadata:
        a_ids = tok.encode(_chat_prompt(tok, ANALYZE_SYS, windows[0]))
        a_out = _strip_think(batch_generate(model, tok, [a_ids], max_tokens=160,
                                            sampler=sampler).texts[0])
        m = re.search(r"\{.*\}", a_out, re.DOTALL)
        marker = None
        if m:
            try:
                meta = json.loads(m.group(0))
                title = meta.get("title") or None
                author = meta.get("author") or None
                marker = (meta.get("narrative_start") or "").strip() or None
            except (json.JSONDecodeError, AttributeError):
                pass
        # Cut the first window at the narrative-start marker; everything before it is front matter.
        if marker:
            idx = windows[0].find(marker)
            if idx == -1:  # fuzzy fallback: shrink the marker word-by-word until it matches
                words = marker.split()
                for k in range(len(words), 2, -1):
                    idx = windows[0].find(" ".join(words[:k]))
                    if idx != -1:
                        break
            if idx > 0:
                removed_frontmatter = windows[0][:idx].strip()
                windows[0] = windows[0][idx:].strip()
        if not windows[0]:  # whole first window was front matter — re-window the rest
            windows = windows[1:]
            if not windows:
                return {"clean_text": "", "title": title, "author": author,
                        "removed_frontmatter": removed_frontmatter}

    # --- Pass B: clean every (frontmatter-trimmed) window, batched. ---
    cleaned: list[str] = []
    for group in _batched(windows, BATCH_SIZE):
        prompts = [tok.encode(_chat_prompt(tok, CLEAN_SYS, w)) for w in group]
        # Allow a generous output budget per window (cleaning roughly preserves length).
        caps = [min(2048, int(len(p) * 1.3) + 64) for p in prompts]
        resp = batch_generate(model, tok, prompts, max_tokens=caps, sampler=sampler)
        cleaned.extend(_strip_think(t) for t in resp.texts)

    # Stitch, de-duplicating the carried-over overlap sentence. There is NO deterministic post-pass:
    # every repair (including line-break hyphens) was the LLM's call.
    stitched = ""
    for piece in cleaned:
        stitched = (stitched + " " + _dedupe_overlap(stitched, piece)).strip()

    return {"clean_text": stitched, "title": title, "author": author,
            "removed_frontmatter": removed_frontmatter}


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
        if self.path.startswith("/v1/clean"):
            self._do_clean()
            return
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
                seed=req.get("seed"),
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

    def _do_clean(self):
        """POST /v1/clean — repair PDF-extracted text + strip front matter. Returns JSON
        (same error shape as the audio path: {"error": ...} with a non-200 status)."""
        length = int(self.headers.get("Content-Length", "0"))
        try:
            req = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            self._json({"error": "invalid JSON"}, 400)
            return
        text = req.get("text") or ""
        if not text.strip():
            self._json({"error": "text required"}, 400)
            return
        if len(text) > CLEAN_MAX_CHARS:
            self._json({"error": f"text too long ({len(text)} chars; max {CLEAN_MAX_CHARS})"}, 413)
            return
        want_metadata = req.get("want_metadata", True)
        try:
            t = time.time()
            out = clean_text(text, want_metadata=bool(want_metadata))
            out["render_seconds"] = round(time.time() - t, 3)
        except Exception as exc:
            self._json({"error": f"{type(exc).__name__}: {exc}"}, 500)
            return
        self._json(out)


class _Server(HTTPServer):
    # The Readalong app fires several chunk requests concurrently (up to 4). This server infers on the
    # main thread (one at a time — see the module docstring), so concurrent connections wait in the OS
    # accept backlog. The stock backlog is 5; raise it so a burst of concurrent chunks is never refused.
    request_queue_size = 64
    # Don't die on a client that hangs up mid-response (e.g. the app cancels a chapter).
    daemon_threads = True


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8123)
    ap.add_argument("--model", help="Back-compat: a single model key/path to preload")
    ap.add_argument("--preload", nargs="*", default=[],
                    help="Model keys/paths to preload (use 'llm' to preload the /v1/clean model)")
    args = ap.parse_args()

    to_preload = list(args.preload) + ([args.model] if args.model else [])
    for m in to_preload:
        if m == "llm":          # the text-cleaning LLM uses its own loader/cache
            get_llm()
        else:
            get_model(m)
    print(f"serving on http://{args.host}:{args.port}/  (single-threaded, main-thread inference)",
          flush=True)
    print(f"  TTS model keys: {', '.join(MODEL_PATHS)}", flush=True)
    print(f"  /v1/clean LLM: {LLM_PATH} (lazy; preload with --preload llm)", flush=True)
    _Server((args.host, args.port), Handler).serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
