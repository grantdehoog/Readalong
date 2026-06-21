from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

from .audio import analyze_wav, concat_wavs, convert_mp3, normalize_silences, wav_duration
from .chunking import TextPart, split_text
from .llm import LlmConfig, prepare_chunks, prepare_narration, prepare_text
from .prompts import MARKUP_RULES
from .model_registry import MODELS, select_models
from .package import assemble_package, chapter_title_from_dir, discover_chapter_dirs
from .presets import get_preset
from .profiles import PROFILES, get_profile
from .sync import build_sync, subdivide_parts
from .textio import normalize_text, read_input, sanitize_for_tts
from .tts import MlxServerBackend, make_backend, validate_wav


MOBY_SAMPLE = """Call me Ishmael. Some years ago--never mind how long precisely--having little or no money in my purse, and nothing particular to interest me on shore, I thought I would sail about a little and see the watery part of the world.

It is a way I have of driving off the spleen and regulating the circulation. Whenever I find myself growing grim about the mouth; whenever it is a damp, drizzly November in my soul; whenever I find myself involuntarily pausing before coffin warehouses, and bringing up the rear of every funeral I meet; and especially whenever my hypos get such an upper hand of me, that it requires a strong moral principle to prevent me from deliberately stepping into the street, and methodically knocking people's hats off--then, I account it high time to get to sea as soon as I can."""


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if args.command == "render":
            render(args)
        elif args.command == "sample":
            sample(args)
        elif args.command == "models":
            models(args)
        elif args.command == "prepare":
            prepare(args)
        elif args.command == "narrate":
            narrate(args)
        elif args.command == "package":
            package(args)
        elif args.command == "inspect-audio":
            inspect_audio(args)
        else:
            parser.print_help()
            return 2
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="readalong")
    subparsers = parser.add_subparsers(dest="command", required=True)

    render_parser = subparsers.add_parser("render", help="Render a PDF or text file")
    render_parser.add_argument("input", type=Path)
    add_common_args(render_parser)
    render_parser.add_argument("--chapter-mode", choices=["chapters", "size", "whole"], default="chapters")
    render_parser.add_argument("--max-chars", type=int, default=4500)
    render_parser.add_argument("--limit-parts", type=int, default=0, help="Render only the first N parts")
    render_parser.add_argument("--page-start", type=int, default=0, help="1-based PDF start page")
    render_parser.add_argument("--page-end", type=int, default=0, help="1-based inclusive PDF end page")
    render_parser.add_argument("--sync-unit", choices=["part", "paragraph", "sentence"], default="part")
    render_parser.add_argument("--trim-silence", action="store_true", help="Deprecated: silence is normalized by default; use --no-fix-silence to disable")

    sample_parser = subparsers.add_parser("sample", help="Render short Moby Dick voice samples")
    add_common_args(sample_parser)
    sample_parser.add_argument(
        "--voices",
        default="af_heart,af_bella,am_adam,bf_emma,bm_george",
        help="Comma-separated voices",
    )
    sample_parser.add_argument("--text", default=MOBY_SAMPLE)

    models_parser = subparsers.add_parser("models", help="List or download known HF model targets")
    models_subparsers = models_parser.add_subparsers(dest="models_command", required=True)
    list_parser = models_subparsers.add_parser("list", help="List model registry")
    list_parser.add_argument("--kind", choices=["all", "tts", "llm"], default="all")
    download_parser = models_subparsers.add_parser("download", help="Download model snapshots from HF")
    download_parser.add_argument("models", nargs="*", default=["default"])
    download_parser.add_argument("--out", type=Path, default=Path("hf_models"))

    prepare_parser = subparsers.add_parser("prepare", help="Run LLM narration-prep prompt trials")
    prepare_parser.add_argument("input", type=Path)
    prepare_parser.add_argument("--out", type=Path, required=True)
    prepare_parser.add_argument("--chapter-mode", choices=["chapters", "size", "whole"], default="chapters")
    prepare_parser.add_argument("--part", type=int, default=1, help="1-based extracted part number")
    prepare_parser.add_argument("--max-chars", type=int, default=9000)
    prepare_parser.add_argument("--page-start", type=int, default=0, help="1-based PDF start page")
    prepare_parser.add_argument("--page-end", type=int, default=0, help="1-based inclusive PDF end page")
    prepare_parser.add_argument("--trial-chars", type=int, default=2500, help="Limit text sent to LLM for quick prompt trials")
    prepare_parser.add_argument("--markup-mode", choices=sorted(MARKUP_RULES), default="plain")
    prepare_parser.add_argument("--target-tts", default="Qwen3-TTS VoiceDesign")
    prepare_parser.add_argument("--style", default="restrained literary audiobook narration")
    prepare_parser.add_argument("--context", default="")
    prepare_parser.add_argument("--llm", choices=["none", "openai", "openai-completions", "ollama"], default="none")
    prepare_parser.add_argument("--llm-url", default="http://127.0.0.1:8080/v1/chat/completions")
    prepare_parser.add_argument("--llm-model", default="local")
    prepare_parser.add_argument("--llm-temperature", type=float, default=0.2)
    prepare_parser.add_argument("--llm-think", action=argparse.BooleanOptionalAction, default=False,
                                help="Allow the prep LLM to use chain-of-thought (off by default)")
    prepare_parser.add_argument("--llm-max-tokens", type=int, default=2048, help="Max tokens for the LLM prep response")

    narrate_parser = subparsers.add_parser(
        "narrate",
        help="LLM-judge pipeline: the LLM splits/cleans/tags text into paragraph chunks, "
             "then a resident TTS server narrates each chunk (no per-segment reload).",
    )
    narrate_parser.add_argument("input", type=Path)
    narrate_parser.add_argument("--out", type=Path, required=True)
    narrate_parser.add_argument("--voice-profile", choices=sorted(PROFILES), default="qwen-voicedesign",
                                help="Per-model voice/tag profile (drives the model-specific judge instructions)")
    narrate_parser.add_argument("--base-voice", default="", help="Override the profile's base voice/description")
    narrate_parser.add_argument("--speech-url", default="http://127.0.0.1:8123/v1/audio/speech",
                                help="Persistent TTS server (scripts/tts_server.py)")
    narrate_parser.add_argument("--speed", type=float, default=0.92)
    narrate_parser.add_argument("--style", default="restrained, warm literary audiobook narration")
    narrate_parser.add_argument("--page-start", type=int, default=0)
    narrate_parser.add_argument("--page-end", type=int, default=0)
    narrate_parser.add_argument("--max-window-chars", type=int, default=2800,
                                help="Chars of source sent to the judge per call (windowed on paragraph breaks)")
    narrate_parser.add_argument("--tts-max-tokens", type=int, default=2000,
                                help="Max audio tokens per chunk (bounds runaway dead air)")
    narrate_parser.add_argument("--limit-chunks", type=int, default=0, help="Render only the first N chunks (testing)")
    # LLM judge (mandatory)
    narrate_parser.add_argument("--llm", choices=["openai", "openai-completions", "ollama"], default="openai")
    narrate_parser.add_argument("--llm-url", default="http://127.0.0.1:8080/v1/chat/completions")
    narrate_parser.add_argument("--llm-model", default="local")
    narrate_parser.add_argument("--llm-api-key", default="",
                                help="Bearer token for a hosted LLM endpoint (e.g. DashScope compatible-mode). "
                                     "Falls back to $DASHSCOPE_API_KEY / $OPENAI_API_KEY if unset.")
    narrate_parser.add_argument("--llm-temperature", type=float, default=0.2)
    narrate_parser.add_argument("--llm-think", action=argparse.BooleanOptionalAction, default=False)
    narrate_parser.add_argument("--llm-max-tokens", type=int, default=3000)
    narrate_parser.add_argument("--fix-silence", action=argparse.BooleanOptionalAction, default=True)
    narrate_parser.add_argument("--silence-threshold", type=float, default=300.0)
    narrate_parser.add_argument("--max-internal-silence", type=float, default=0.7)
    narrate_parser.add_argument("--edge-silence", type=float, default=0.10)

    package_parser = subparsers.add_parser(
        "package",
        help="Assemble rendered chapters into a self-contained 2-file readalong package "
             "(one combined WAV + readalong.json with inline timing).",
    )
    package_parser.add_argument("inputs", nargs="+", type=Path,
                                help="A parent dir containing chNN/ folders, or explicit chapter dirs")
    package_parser.add_argument("--out", type=Path, required=True, help="Package output folder")
    package_parser.add_argument("--title", required=True)
    package_parser.add_argument("--author", default="")
    package_parser.add_argument("--model", default="Qwen3-TTS 1.7B VoiceDesign")
    package_parser.add_argument("--voice", default="Warm mature literary narrator")
    package_parser.add_argument("--accent", default="#65D1FF")
    package_parser.add_argument("--audio-name", default="", help="Combined WAV filename (default: <Title>.wav)")

    inspect_parser = subparsers.add_parser("inspect-audio", help="Analyze WAV silence and timing")
    inspect_parser.add_argument("paths", nargs="+", type=Path)
    inspect_parser.add_argument("--out", type=Path, default=None)
    inspect_parser.add_argument("--silence-threshold", type=float, default=300.0)
    return parser


def resolve_llm_api_key(args: argparse.Namespace) -> str:
    """Resolve the LLM bearer token: explicit --llm-api-key, else common env vars.

    Lets hosted OpenAI-compatible endpoints (notably DashScope compatible-mode) be used
    without putting the key on the command line. Empty for local mlx_lm/ollama servers,
    which need no auth.
    """
    return (
        getattr(args, "llm_api_key", "")
        or os.environ.get("DASHSCOPE_API_KEY", "")
        or os.environ.get("OPENAI_API_KEY", "")
    )


def add_common_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--tts-backend", choices=["kokoro", "openai-speech", "command", "debug"], default="kokoro")
    parser.add_argument("--voice", default="af_heart")
    parser.add_argument("--lang-code", default="a", help="Kokoro language code, e.g. a=American English, b=British English")
    parser.add_argument("--speech-url", default="http://127.0.0.1:8000/v1/audio/speech")
    parser.add_argument("--speech-model", default="local-tts")
    parser.add_argument(
        "--tts-command",
        default="",
        help="Shell template for command backend. Placeholders: {input} {output} {output_dir} {output_stem} {voice} {speed} {model}",
    )
    parser.add_argument("--tts-model-path", default="", help="Model path passed to {model} in --tts-command")
    parser.add_argument("--preset", choices=["audiobook", "calm", "expressive"], default="audiobook")
    parser.add_argument("--speed", type=float, default=0.0, help="Override preset speed")
    parser.add_argument("--llm", choices=["none", "openai", "openai-completions", "ollama"], default="none")
    parser.add_argument("--llm-url", default="http://127.0.0.1:8080/v1/chat/completions")
    parser.add_argument("--llm-model", default="local")
    parser.add_argument("--llm-api-key", default="",
                        help="Bearer token for a hosted LLM endpoint (e.g. DashScope compatible-mode). "
                             "Falls back to $DASHSCOPE_API_KEY / $OPENAI_API_KEY if unset.")
    parser.add_argument("--llm-temperature", type=float, default=0.2)
    parser.add_argument("--llm-think", action=argparse.BooleanOptionalAction, default=False,
                        help="Allow the prep LLM to use chain-of-thought (off by default; reasoning models otherwise return empty text)")
    parser.add_argument("--llm-max-tokens", type=int, default=2048, help="Max tokens for the LLM prep response")
    parser.add_argument(
        "--markup-mode",
        choices=sorted(MARKUP_RULES),
        default="tts-script",
        help="LLM narration-prep mode (used only when --llm is not none)",
    )
    parser.add_argument("--target-tts", default="Qwen3-TTS VoiceDesign", help="TTS target name passed to the narration-prep prompt")
    parser.add_argument("--narration-style", default="", help="Override the preset narration style sent to the LLM prep prompt")
    # Silence/gap handling (read-along quality). On by default.
    parser.add_argument("--fix-silence", action=argparse.BooleanOptionalAction, default=True,
                        help="Trim edge silence and compress over-long internal silences in each segment")
    parser.add_argument("--silence-threshold", type=float, default=300.0, help="RMS below this counts as silence")
    parser.add_argument("--max-internal-silence", type=float, default=0.6, help="Cap (seconds) for any pause inside a segment")
    parser.add_argument("--edge-silence", type=float, default=0.08, help="Silence (seconds) kept at each segment edge")
    parser.add_argument("--max-audio-seconds", type=float, default=45.0,
                        help="Bound used to size {max_tokens} for the command backend, limiting runaway dead air")
    parser.add_argument("--sanitize", action=argparse.BooleanOptionalAction, default=True,
                        help="Clean text (drop markup/symbol lines, ensure terminal punctuation) before TTS")
    parser.add_argument("--retry-degenerate", action=argparse.BooleanOptionalAction, default=True,
                        help="Re-synthesize a segment once if it renders as near-silent")
    parser.add_argument("--mp3", action="store_true", help="Also write MP3 outputs when ffmpeg is installed")
    parser.add_argument("--no-combined", action="store_true", help="Skip combined full-book WAV/MP3")


def render(args: argparse.Namespace) -> None:
    preset = get_preset(args.preset)
    speed = args.speed if args.speed > 0 else preset.speed
    text = normalize_text(read_input(args.input, page_start=args.page_start, page_end=args.page_end))
    parts = split_text(text, mode=args.chapter_mode, max_chars=args.max_chars)
    parts = subdivide_parts(parts, args.sync_unit)
    if args.limit_parts:
        parts = parts[: args.limit_parts]
    render_parts(args, parts, speed, preset.style, preset.tags_allowed)


def sample(args: argparse.Namespace) -> None:
    preset = get_preset(args.preset)
    speed = args.speed if args.speed > 0 else preset.speed
    voices = [voice.strip() for voice in args.voices.split(",") if voice.strip()]
    if not voices:
        raise ValueError("--voices is empty; provide at least one comma-separated voice")
    parts = [
        TextPart(index=i, title=f"sample-{voice}", text=args.text)
        for i, voice in enumerate(voices, start=1)
    ]
    args.no_combined = True
    manifest = []
    for part, voice in zip(parts, voices):
        args.voice = voice
        manifest.extend(render_parts(args, [part], speed, preset.style, preset.tags_allowed, return_manifest=True))
    args.out.mkdir(parents=True, exist_ok=True)
    write_manifest(args.out, manifest)
    write_sync(args.out, manifest)


def prepare(args: argparse.Namespace) -> None:
    text = normalize_text(read_input(args.input, page_start=args.page_start, page_end=args.page_end))
    parts = split_text(text, mode=args.chapter_mode, max_chars=args.max_chars)
    if args.part < 1 or args.part > len(parts):
        raise ValueError(f"--part must be between 1 and {len(parts)}")
    part = parts[args.part - 1]
    source = part.text[: args.trial_chars] if args.trial_chars else part.text
    llm_config = LlmConfig(
        backend=args.llm,
        url=args.llm_url,
        model=args.llm_model,
        temperature=args.llm_temperature,
        timeout=600,
        think=args.llm_think,
        max_tokens=args.llm_max_tokens,
        api_key=resolve_llm_api_key(args),
    )
    prepared = prepare_narration(
        source,
        target_tts=args.target_tts,
        markup_mode=args.markup_mode,
        style=args.style,
        context=args.context,
        config=llm_config,
    )
    args.out.mkdir(parents=True, exist_ok=True)
    stem = f"{part.index:04d}-{slugify(part.title)}-{args.markup_mode}"
    source_path = args.out / f"{stem}.source.txt"
    output_path = args.out / f"{stem}.prepared.txt"
    source_path.write_text(source + "\n", encoding="utf-8")
    output_path.write_text(prepared + "\n", encoding="utf-8")
    meta = {
        "part": part.index,
        "title": part.title,
        "markup_mode": args.markup_mode,
        "target_tts": args.target_tts,
        "llm": args.llm,
        "llm_model": args.llm_model,
        "source": str(source_path),
        "prepared": str(output_path),
        "source_chars": len(source),
        "prepared_chars": len(prepared),
    }
    (args.out / f"{stem}.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(meta, indent=2))


def narrate(args: argparse.Namespace) -> None:
    """LLM-judge narration pipeline: the LLM decides chunk boundaries, cleans the
    text, and tags it for the target model; a resident TTS server narrates each
    paragraph-sized chunk. Produces paragraph-level (not choppy sentence-level) audio."""
    profile = get_profile(args.voice_profile)
    base_voice = args.base_voice or profile.base_voice
    if profile.backend != "mlx-server":
        raise RuntimeError(
            f"narrate currently drives the mlx-server backend; profile {profile.key!r} uses "
            f"{profile.backend!r}. Run scripts/tts_server.py for an mlx-server profile."
        )

    text = normalize_text(read_input(args.input, page_start=args.page_start, page_end=args.page_end))
    llm_config = LlmConfig(
        backend=args.llm, url=args.llm_url, model=args.llm_model,
        temperature=args.llm_temperature, timeout=600,
        think=args.llm_think, max_tokens=args.llm_max_tokens,
        api_key=resolve_llm_api_key(args),
    )
    print(f"judge: chunking/cleaning/tagging {len(text):,} chars for {profile.name} "
          f"via {args.llm_model}", flush=True)
    chunks = prepare_chunks(text, profile, args.style, llm_config,
                            max_window_chars=args.max_window_chars)
    if args.limit_chunks:
        chunks = chunks[: args.limit_chunks]
    if not chunks:
        raise RuntimeError("judge returned no chunks")

    out = args.out
    text_dir = out / "text"
    audio_dir = out / "audio"
    out.mkdir(parents=True, exist_ok=True)
    text_dir.mkdir(exist_ok=True)
    audio_dir.mkdir(exist_ok=True)

    backend = MlxServerBackend(url=args.speech_url, control=profile.control,
                               max_tokens=args.tts_max_tokens)

    manifest: list[dict[str, object]] = []
    wavs: list[Path] = []
    total = len(chunks)
    for i, chunk in enumerate(chunks, start=1):
        stem = f"{i:04d}"
        if profile.control == "instruct" and chunk["delivery"]:
            voice_arg = f"{base_voice}; {chunk['delivery']}"
        else:
            voice_arg = base_voice
        text_path = text_dir / f"{stem}.txt"
        wav_path = audio_dir / f"{stem}.wav"
        text_path.write_text(chunk["text"] + "\n", encoding="utf-8")
        print(f"narrate {stem}/{total:04d}  [{chunk['delivery'] or '—'}]  "
              f"{chunk['text'][:54]!r}", flush=True)
        backend.synthesize(chunk["text"], wav_path, voice=voice_arg, speed=args.speed)
        validate_wav(wav_path)
        fix_info = None
        if args.fix_silence:
            fix_info = normalize_silences(
                wav_path, silence_threshold=args.silence_threshold,
                edge_silence=args.edge_silence, max_internal_silence=args.max_internal_silence,
            )
        analysis = analyze_wav(wav_path, silence_threshold=args.silence_threshold)
        duration = round(wav_duration(wav_path), 3)
        item: dict[str, object] = {
            "index": i, "title": f"chunk {i}", "voice": voice_arg,
            "delivery": chunk["delivery"], "text": str(text_path), "wav": str(wav_path),
            "duration_seconds": duration, "audio_analysis": analysis,
        }
        if fix_info:
            item["silence_fix"] = fix_info
        warnings = _segment_warnings(chunk["text"], duration, analysis, fix_info)
        if warnings:
            item["warnings"] = warnings
            for w in warnings:
                print(f"  warning [{stem}]: {w}", flush=True)
        manifest.append(item)
        wavs.append(wav_path)

    concat_wavs(wavs, out / "book.wav")
    write_manifest(out, manifest)
    write_sync(out, manifest)
    secs = sum(float(m["duration_seconds"]) for m in manifest)
    print(f"done: {len(manifest)} chunks, {secs/60:.1f} min audio -> {out}", flush=True)


def package(args: argparse.Namespace) -> None:
    """Assemble rendered chapters into a 2-file readalong/2 package."""
    chapters: list[tuple[Path, str]] = []
    if len(args.inputs) == 1 and args.inputs[0].is_dir() and not (args.inputs[0] / "sync.json").exists():
        chapters = discover_chapter_dirs(args.inputs[0])  # parent dir of chNN/
    if not chapters:
        chapters = [(d, chapter_title_from_dir(d)) for d in args.inputs]
    if not chapters:
        raise ValueError("no rendered chapters found (expected folders with book.wav + sync.json)")

    out = assemble_package(
        chapters, args.out, title=args.title, author=args.author,
        model=args.model, voice=args.voice, accent=args.accent,
        audio_name=args.audio_name or None,
    )
    manifest = json.loads((out / "readalong.json").read_text())
    print(f"packaged {len(manifest['chapters'])} chapters -> {out}")
    print(f"  files: {manifest['audio']}, readalong.json  ·  {manifest['duration']/60:.1f} min")


def render_parts(
    args: argparse.Namespace,
    parts: list[TextPart],
    speed: float,
    style: str,
    tags_allowed: bool,
    return_manifest: bool = False,
) -> list[dict[str, object]]:
    args.out.mkdir(parents=True, exist_ok=True)
    text_dir = args.out / "text"
    audio_dir = args.out / "audio"
    text_dir.mkdir(exist_ok=True)
    audio_dir.mkdir(exist_ok=True)

    backend = make_backend(
        args.tts_backend,
        args.speech_url,
        args.speech_model,
        args.lang_code,
        command=args.tts_command,
        model_path=args.tts_model_path,
        max_audio_seconds=getattr(args, "max_audio_seconds", 28.0),
    )
    llm_config = LlmConfig(
        backend=args.llm,
        url=args.llm_url,
        model=args.llm_model,
        temperature=args.llm_temperature,
        think=getattr(args, "llm_think", False),
        max_tokens=getattr(args, "llm_max_tokens", 2048),
        api_key=resolve_llm_api_key(args),
    )
    markup_mode = getattr(args, "markup_mode", "tts-script")
    narration_style = getattr(args, "narration_style", "") or style
    sanitize = getattr(args, "sanitize", True)
    fix_silence = getattr(args, "fix_silence", True)
    silence_threshold = getattr(args, "silence_threshold", 300.0)

    manifest: list[dict[str, object]] = []
    wavs: list[Path] = []
    for part in parts:
        stem = f"{part.index:04d}-{slugify(part.title)}"
        prepared = prepare_chunk(
            part.text,
            llm_config=llm_config,
            markup_mode=markup_mode,
            style=narration_style,
            tags_allowed=tags_allowed,
            target_tts=getattr(args, "target_tts", "Qwen3-TTS VoiceDesign"),
        )
        if sanitize:
            prepared = sanitize_for_tts(prepared, keep_tags=markup_mode in {"ssml-lite", "higgs"})
        text_path = text_dir / f"{stem}.txt"
        wav_path = audio_dir / f"{stem}.wav"
        text_path.write_text(prepared + "\n", encoding="utf-8")
        print(f"rendering {stem} with voice={args.voice} speed={speed}")
        warnings = _synthesize_segment(
            backend, prepared, wav_path, args.voice, speed,
            retry_degenerate=getattr(args, "retry_degenerate", True),
            silence_threshold=silence_threshold,
        )
        fix_info = None
        if fix_silence:
            fix_info = normalize_silences(
                wav_path,
                silence_threshold=silence_threshold,
                edge_silence=getattr(args, "edge_silence", 0.08),
                max_internal_silence=getattr(args, "max_internal_silence", 0.6),
            )
        analysis = analyze_wav(wav_path, silence_threshold=silence_threshold)
        duration = round(wav_duration(wav_path), 3)
        warnings.extend(_segment_warnings(prepared, duration, analysis, fix_info))
        item = {
            "index": part.index,
            "title": part.title,
            "voice": args.voice,
            "preset": args.preset,
            "text": str(text_path),
            "wav": str(wav_path),
            "duration_seconds": duration,
            "audio_analysis": analysis,
        }
        if fix_info:
            item["silence_fix"] = fix_info
        if warnings:
            item["warnings"] = warnings
            for warning in warnings:
                print(f"  warning [{stem}]: {warning}")
        if args.mp3:
            mp3_path = audio_dir / f"{stem}.mp3"
            if convert_mp3(wav_path, mp3_path):
                item["mp3"] = str(mp3_path)
            else:
                item["mp3_error"] = "ffmpeg not found or conversion failed"
        manifest.append(item)
        wavs.append(wav_path)

    if not args.no_combined and wavs:
        combined = args.out / "book.wav"
        concat_wavs(wavs, combined)
        if args.mp3:
            convert_mp3(combined, args.out / "book.mp3")

    # In sub-render mode (e.g. `sample`, which calls this once per voice) the caller owns the
    # final manifest/sync.json over the full set of parts. Writing them here per call would
    # leave manifest.json and sync.json describing only the last part.
    if not return_manifest:
        write_manifest(args.out, manifest)
        write_sync(args.out, manifest)
    return manifest if return_manifest else []


def prepare_chunk(
    text: str,
    llm_config: LlmConfig,
    markup_mode: str,
    style: str,
    tags_allowed: bool,
    target_tts: str,
) -> str:
    """Run the LLM text-prep stage, using the richer narration prompt when a markup mode is set."""
    if llm_config.backend == "none":
        return text
    if markup_mode and markup_mode in MARKUP_RULES:
        return prepare_narration(
            text,
            target_tts=target_tts,
            markup_mode=markup_mode,
            style=style,
            context="",
            config=llm_config,
        )
    return prepare_text(text, style, tags_allowed, llm_config)


def _synthesize_segment(
    backend,
    text: str,
    wav_path: Path,
    voice: str,
    speed: float,
    retry_degenerate: bool,
    silence_threshold: float,
) -> list[str]:
    """Synthesize one segment, retrying once if the model returns near-silent audio."""
    warnings: list[str] = []
    backend.synthesize(text, wav_path, voice=voice, speed=speed)
    validate_wav(wav_path)
    if not retry_degenerate:
        return warnings
    analysis = analyze_wav(wav_path, silence_threshold=silence_threshold)
    voiced = analysis["duration_seconds"] * (1.0 - analysis["silent_ratio"])
    if voiced < 0.25:
        warnings.append("near-silent render; retried once")
        backend.synthesize(text, wav_path, voice=voice, speed=speed)
        validate_wav(wav_path)
        analysis = analyze_wav(wav_path, silence_threshold=silence_threshold)
        if analysis["duration_seconds"] * (1.0 - analysis["silent_ratio"]) < 0.25:
            warnings.append("still near-silent after retry; check this segment")
    return warnings


def _segment_warnings(text: str, duration: float, analysis: dict, fix_info: dict | None) -> list[str]:
    """Flag segments whose audio is implausibly long for the text (runaway/looping)."""
    warnings: list[str] = []
    chars = len(text.strip())
    if chars >= 20:
        expected = chars / 13.0  # ~13 chars/sec of narration
        if duration > max(8.0, expected * 2.5):
            warnings.append(
                f"audio {duration:.1f}s is long for {chars} chars (~{expected:.1f}s expected); possible runaway"
            )
    if analysis.get("long_silences"):
        longest = max(s["duration"] for s in analysis["long_silences"])
        warnings.append(f"{len(analysis['long_silences'])} long silence(s) remain (max {longest:.1f}s)")
    if fix_info and fix_info.get("near_silent"):
        warnings.append("segment was near-silent after synthesis")
    return warnings


def write_manifest(out_dir: Path, manifest: list[dict[str, object]]) -> None:
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")


def write_sync(out_dir: Path, manifest: list[dict[str, object]]) -> None:
    (out_dir / "sync.json").write_text(json.dumps(build_sync(manifest), indent=2) + "\n", encoding="utf-8")


def models(args: argparse.Namespace) -> None:
    if args.models_command == "list":
        for spec in MODELS.values():
            if args.kind != "all" and spec.kind != args.kind:
                continue
            print(f"{spec.key:18} {spec.kind:3} {spec.size_hint:10} {spec.repo_id}")
            print(f"  {spec.use}")
        return

    if args.models_command == "download":
        try:
            from huggingface_hub import snapshot_download
        except ImportError as exc:
            raise RuntimeError("Model downloads require huggingface_hub") from exc

        args.out.mkdir(parents=True, exist_ok=True)
        for spec in select_models(args.models):
            target = args.out / spec.repo_id.replace("/", "__")
            print(f"downloading {spec.key}: {spec.repo_id} -> {target}")
            snapshot_download(repo_id=spec.repo_id, local_dir=target)
        return

    raise ValueError(f"Unknown models command: {args.models_command}")


def inspect_audio(args: argparse.Namespace) -> None:
    results = []
    for path in args.paths:
        if path.is_dir():
            wavs = sorted(path.rglob("*.wav"))
        else:
            wavs = [path]
        for wav in wavs:
            result = analyze_wav(wav, silence_threshold=args.silence_threshold)
            result["path"] = str(wav)
            results.append(result)
            long_count = len(result["long_silences"])
            print(
                f"{wav}: duration={result['duration_seconds']}s "
                f"silent_ratio={result['silent_ratio']} long_silences={long_count} "
                f"leading={result['leading_silence_seconds']}s trailing={result['trailing_silence_seconds']}s"
            )
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")


def slugify(value: str) -> str:
    chars = []
    for char in value.lower():
        if char.isalnum():
            chars.append(char)
        elif chars and chars[-1] != "-":
            chars.append("-")
    return "".join(chars).strip("-")[:80] or "part"


if __name__ == "__main__":
    raise SystemExit(main())
