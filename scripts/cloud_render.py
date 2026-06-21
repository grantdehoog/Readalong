#!/usr/bin/env python3
"""End-to-end CLOUD audiobook render — text/PDF in, Readalong package out, NO local models.

This is the "upload a book → audiobook" path on Alibaba Cloud Model Studio (DashScope).
It runs the exact same LLM-judge pipeline as the local flow, but every model call goes
to the cloud under the user's own key:

  1. read + normalize the input (text or PDF) and split into chapters,
  2. ask the cloud Qwen chat model (the LLM judge) to split each chapter into clean,
     paragraph-sized, delivery-tagged chunks  (readalong.llm.prepare_chunks),
  3. synthesize each chunk with cloud TTS (qwen3-tts-flash)  (readalong.cloud_tts),
  4. normalize silence, build the inline timeline, and assemble a self-contained
     2-file `readalong/2` package (one combined WAV + readalong.json).

No tts_server / mlx_lm server is needed — synthesis and judging both call the REST API
directly, in-process. The produced package imports into the tvOS app unchanged.

Example (short excerpt, cheap):
    .venv314/bin/python scripts/cloud_render.py "books/East Of Eden.pdf" \
        --out out/cloud-eoe --title "East of Eden" --author "John Steinbeck" \
        --voice narrator --page-start 9 --page-end 9 --max-chars 600 --limit-chunks 2

Cost: billed per LLM token (judge) + per TTS character. Keep --limit-chunks small while
testing. Use --dry-run to run only the judge (no TTS) and preview the chunk plan.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))

from readalong.audio import analyze_wav, concat_wavs, normalize_silences, wav_duration  # noqa: E402
from readalong.chunking import split_text  # noqa: E402
from readalong.cloud_config import load_cloud_config  # noqa: E402
from readalong.cloud_tts import CloudTtsClient, DEFAULT_TTS_MODEL, DEFAULT_VOICE  # noqa: E402
from readalong.cloud_voices import load_voice_map  # noqa: E402
from readalong.llm import LlmConfig, prepare_chunks  # noqa: E402
from readalong.package import assemble_package, slug  # noqa: E402
from readalong.profiles import get_profile  # noqa: E402
from readalong.sync import build_sync  # noqa: E402
from readalong.textio import normalize_text, read_input, sanitize_for_tts  # noqa: E402


# The cloud uses a clean named/aliased voice and a per-chunk instruct directive, exactly
# like the local VoiceDesign profile — so we reuse that profile's judge instructions
# (clean prose + a meaningful @delivery: note per paragraph). The base "voice" here is a
# DashScope voice id/alias, not a description.
JUDGE_PROFILE = "qwen-voicedesign"


def _render_chapter(
    title: str,
    body: str,
    ch_dir: Path,
    *,
    tts: CloudTtsClient,
    llm: LlmConfig,
    base_voice: str,
    style: str,
    max_window_chars: int,
    limit_chunks: int,
    fix_silence: bool,
    dry_run: bool,
) -> dict:
    """Judge + synthesize one chapter into ch_dir (book.wav + sync.json + manifest.json)."""
    profile = get_profile(JUDGE_PROFILE)
    print(f"  judge: chunking/cleaning/tagging {len(body):,} chars ...", flush=True)
    chunks = prepare_chunks(body, profile, style, llm, max_window_chars=max_window_chars)
    if limit_chunks:
        chunks = chunks[:limit_chunks]
    if not chunks:
        raise RuntimeError(f"judge returned no chunks for {title!r}")
    print(f"  judge: {len(chunks)} chunk(s)", flush=True)

    ch_dir.mkdir(parents=True, exist_ok=True)
    text_dir = ch_dir / "text"
    audio_dir = ch_dir / "audio"
    text_dir.mkdir(exist_ok=True)
    audio_dir.mkdir(exist_ok=True)

    manifest: list[dict] = []
    wavs: list[Path] = []
    for i, chunk in enumerate(chunks, start=1):
        stem = f"{i:04d}"
        # Clean the prose for plain TTS (drop any markup the judge leaked), like the
        # local pipeline's sanitize step.
        clean_text = sanitize_for_tts(chunk["text"], keep_tags=False)
        instruct = chunk["delivery"] or None
        (text_dir / f"{stem}.txt").write_text(clean_text + "\n", encoding="utf-8")
        wav_path = audio_dir / f"{stem}.wav"
        chars = len(clean_text)
        print(f"  tts {stem}/{len(chunks):04d} [{chunk['delivery'] or '—'}] "
              f"{chars}c {clean_text[:48]!r}", flush=True)
        if dry_run:
            continue
        audio = tts.synthesize(clean_text, voice=base_voice, instruct=instruct)
        wav_path.write_bytes(audio)
        if fix_silence:
            normalize_silences(wav_path)
        duration = round(wav_duration(wav_path), 3)
        manifest.append({
            "index": i, "title": f"chunk {i}", "voice": base_voice,
            "delivery": chunk["delivery"], "text": str(text_dir / f"{stem}.txt"),
            "wav": str(wav_path), "duration_seconds": duration,
            "audio_analysis": analyze_wav(wav_path),
            "chars": chars,
        })
        wavs.append(wav_path)

    if dry_run:
        return {"chunks": len(chunks), "audio_seconds": 0.0, "chars": sum(len(c["text"]) for c in chunks)}

    concat_wavs(wavs, ch_dir / "book.wav")
    (ch_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    (ch_dir / "sync.json").write_text(json.dumps(build_sync(manifest), indent=2) + "\n", encoding="utf-8")
    audio_s = round(sum(float(m["duration_seconds"]) for m in manifest), 1)
    chars = sum(int(m["chars"]) for m in manifest)
    print(f"  chapter done: {len(manifest)} chunks, {audio_s}s audio, {chars} TTS chars", flush=True)
    return {"chunks": len(manifest), "audio_seconds": audio_s, "chars": chars}


def main() -> int:
    ap = argparse.ArgumentParser(description="Cloud (DashScope) end-to-end audiobook render")
    ap.add_argument("input", type=Path, help="Text or PDF file")
    ap.add_argument("--out", type=Path, required=True, help="Output dir (render + package)")
    ap.add_argument("--title", required=True)
    ap.add_argument("--author", default="")
    # Voice: a friendly alias (narrator, warm-female, …), a real DashScope voice id, or an
    # enrolled clone name from out/cloud-voices.json.
    ap.add_argument("--voice", default=DEFAULT_VOICE)
    ap.add_argument("--tts-model", default=DEFAULT_TTS_MODEL)
    ap.add_argument("--voices-file", type=Path, default=ROOT / "out" / "cloud-voices.json")
    # LLM judge (cloud, OpenAI-compatible). Key is taken from the env file automatically.
    ap.add_argument("--llm-model", default="qwen-plus")
    ap.add_argument("--llm-temperature", type=float, default=0.2)
    ap.add_argument("--llm-max-tokens", type=int, default=3000)
    ap.add_argument("--style", default="restrained, warm literary audiobook narration")
    # Text scoping (keep test runs short + cheap).
    ap.add_argument("--chapter-mode", choices=["chapters", "size", "whole"], default="chapters")
    ap.add_argument("--max-chars", type=int, default=4500)
    ap.add_argument("--max-window-chars", type=int, default=2800)
    ap.add_argument("--page-start", type=int, default=0)
    ap.add_argument("--page-end", type=int, default=0)
    ap.add_argument("--limit-parts", type=int, default=0, help="Render only the first N chapters/parts")
    ap.add_argument("--limit-chunks", type=int, default=0, help="Render only the first N chunks per part")
    ap.add_argument("--no-fix-silence", action="store_true")
    ap.add_argument("--dry-run", action="store_true", help="Run the judge only (no TTS); preview the plan")
    args = ap.parse_args()

    cfg = load_cloud_config()
    api_key = cfg.api_key  # used only as the LLM bearer; never printed
    tts = CloudTtsClient(config=cfg, model=args.tts_model)

    # Resolve a clone name → its real voice id + VC model, if the voice is an enrolled clone.
    clones = load_voice_map(args.voices_file)
    base_voice = args.voice
    entry = clones.get(args.voice)
    if entry and entry.get("voice_id"):
        base_voice = entry["voice_id"]
        tts = CloudTtsClient(config=cfg, model=entry.get("model", args.tts_model))
        print(f"using cloned voice {args.voice!r} -> {base_voice} (model {tts.model})")

    llm = LlmConfig(
        backend="openai", url=cfg.chat_url(), model=args.llm_model,
        temperature=args.llm_temperature, timeout=600, max_tokens=args.llm_max_tokens,
        api_key=api_key,
    )

    text = normalize_text(read_input(args.input, page_start=args.page_start, page_end=args.page_end))
    parts = split_text(text, mode=args.chapter_mode, max_chars=args.max_chars)
    if args.limit_parts:
        parts = parts[: args.limit_parts]
    if not parts:
        raise RuntimeError("no text parts found in input")

    print(f"cloud render: {len(parts)} part(s) · LLM judge={args.llm_model} · "
          f"TTS={args.tts_model} voice={base_voice}", flush=True)

    args.out.mkdir(parents=True, exist_ok=True)
    render_dir = args.out / "render"
    render_dir.mkdir(exist_ok=True)
    fix_silence = not args.no_fix_silence

    t0 = time.time()
    chapters: list[tuple[Path, str]] = []
    totals = {"chunks": 0, "audio_seconds": 0.0, "chars": 0}
    for n, part in enumerate(parts, start=1):
        ch_dir = render_dir / f"ch{n:02d}"
        print(f"[ch{n:02d}] {part.title} · {len(part.text):,} chars", flush=True)
        info = _render_chapter(
            part.title, part.text, ch_dir,
            tts=tts, llm=llm, base_voice=base_voice, style=args.style,
            max_window_chars=args.max_window_chars, limit_chunks=args.limit_chunks,
            fix_silence=fix_silence, dry_run=args.dry_run,
        )
        for k in totals:
            totals[k] += info[k]
        if not args.dry_run:
            chapters.append((ch_dir, part.title))

    if args.dry_run:
        print(f"\nDRY RUN complete: {totals['chunks']} chunks planned, "
              f"~{totals['chars']} TTS chars (no audio synthesized).")
        return 0

    pkg_dir = args.out / f"{slug(args.title)}_readalong"
    assemble_package(
        chapters, pkg_dir, title=args.title, author=args.author,
        model=f"DashScope {args.tts_model}", voice=str(base_voice),
        audio_name=f"{slug(args.title)}.wav",
    )
    manifest = json.loads((pkg_dir / "readalong.json").read_text())
    dt = time.time() - t0
    print(f"\nDONE in {dt:.1f}s · {totals['chunks']} chunks · "
          f"{totals['audio_seconds']:.1f}s audio · {totals['chars']} TTS chars")
    print(f"package -> {pkg_dir}")
    print(f"  {manifest['audio']} + readalong.json · {len(manifest['chapters'])} chapter(s) · "
          f"{manifest['duration']:.1f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
