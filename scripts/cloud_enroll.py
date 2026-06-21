#!/usr/bin/env python3
"""Enroll (clone) a voice on Alibaba Cloud Model Studio (DashScope) from a reference WAV.

Voice cloning lets a user narrate a whole book in *their own* voice (or any reference
speaker) through the cloud. The reference audio is uploaded inline (base64) to the Qwen
voice-enrollment API, which extracts the timbre and returns a reusable voice id. We
persist ``name -> {voice_id, model}`` to out/cloud-voices.json so the cloud TTS server
and cloud_render.py can synthesize with the clone by friendly name.

Reference audio: ~10–20s (max 60s) of clean, continuous speech, mono WAV, ≥24kHz, <10MB.

Commands:
    # enroll a local WAV under a friendly name
    .venv314/bin/python scripts/cloud_enroll.py enroll out/ref.wav --name grant [--test]

    # list / delete locally-cached clones
    .venv314/bin/python scripts/cloud_enroll.py list
    .venv314/bin/python scripts/cloud_enroll.py delete grant [--server]

Then render in that voice:
    .venv314/bin/python scripts/cloud_render.py book.txt --out out/x --title T --voice grant
"""

from __future__ import annotations

import argparse
import sys
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))

from readalong.cloud_config import load_cloud_config  # noqa: E402
from readalong.cloud_tts import (  # noqa: E402
    DEFAULT_VC_TARGET_MODEL,
    CloudTtsClient,
    VoiceEnrollmentClient,
)
from readalong.cloud_voices import (  # noqa: E402
    DEFAULT_PATH,
    load_voice_map,
    remove_voice,
    save_voice,
)

DEFAULT_VOICES_FILE = ROOT / "out" / "cloud-voices.json"


def _check_reference(path: Path) -> None:
    """Warn (don't hard-fail) if the reference clip looks outside the recommended bounds.

    DashScope wants ~10–20s of clean speech. We only warn so short test clips still go
    through; the API itself enforces hard limits and will error if truly unusable.
    """
    if path.suffix.lower() != ".wav":
        print(f"  note: {path.name} is not .wav; DashScope also accepts mp3/m4a, sending as-is")
        return
    with wave.open(str(path), "rb") as w:
        dur = w.getnframes() / float(w.getframerate())
        rate = w.getframerate()
    if dur < 3:
        print(f"  warning: reference is only {dur:.1f}s; DashScope needs ≥3s (≥10s recommended)")
    elif dur > 60:
        print(f"  warning: reference is {dur:.1f}s; max is 60s — consider trimming")
    if rate < 24000:
        print(f"  warning: reference is {rate}Hz; ≥24kHz recommended for Qwen voice clone")


def cmd_enroll(args: argparse.Namespace) -> int:
    cfg = load_cloud_config()
    ref = args.audio
    if not ref.exists():
        print(f"error: reference audio not found: {ref}", file=sys.stderr)
        return 1
    _check_reference(ref)
    mime = "audio/wav" if ref.suffix.lower() == ".wav" else f"audio/{ref.suffix.lstrip('.')}"

    enroller = VoiceEnrollmentClient(config=cfg, target_model=args.target_model)
    print(f"enrolling {ref.name} as {args.name!r} on {args.target_model} ...")
    voice_id = enroller.enroll(ref.read_bytes(), preferred_name=args.name, mime=mime)
    path = save_voice(args.name, voice_id, args.target_model,
                      source=str(ref), path=args.voices_file)
    print(f"  enrolled: voice_id={voice_id}")
    print(f"  saved {args.name!r} -> {path}")

    if args.test:
        text = "This is a test of my cloned voice for the Readalong audiobook reader."
        out = args.voices_file.parent / f"clone_{args.name}_test.wav"
        out.parent.mkdir(parents=True, exist_ok=True)
        audio = CloudTtsClient(config=cfg, model=args.target_model).synthesize(text, voice=voice_id)
        out.write_bytes(audio)
        with wave.open(str(out), "rb") as w:
            dur = w.getnframes() / float(w.getframerate())
        print(f"  test clip ({len(text)} chars) -> {out} ({dur:.1f}s)")
    return 0


def cmd_list(args: argparse.Namespace) -> int:
    voices = load_voice_map(args.voices_file)
    if not voices:
        print(f"no cloned voices in {args.voices_file}")
        return 0
    print(f"cloned voices in {args.voices_file}:")
    for name, entry in sorted(voices.items()):
        # A hand-edited registry entry may be missing voice_id; show '?' rather than crash.
        print(f"  {name:16} {entry.get('voice_id', '?')}  (model {entry.get('model','?')})")
    return 0


def cmd_delete(args: argparse.Namespace) -> int:
    voices = load_voice_map(args.voices_file)
    entry = voices.get(args.name)
    if args.server and entry:
        # Best-effort server-side delete (frees the enrolled voice on DashScope).
        cfg = load_cloud_config()
        try:
            VoiceEnrollmentClient(config=cfg, target_model=entry.get("model", DEFAULT_VC_TARGET_MODEL)) \
                .delete_voice(entry["voice_id"])
            print(f"  deleted server-side: {entry['voice_id']}")
        except Exception as exc:  # noqa: BLE001
            print(f"  warning: server-side delete failed ({exc}); removing local entry anyway")
    removed = remove_voice(args.name, args.voices_file)
    print(f"{'removed' if removed else 'not found'}: {args.name}")
    return 0 if removed else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="DashScope voice cloning / enrollment")
    ap.add_argument("--voices-file", type=Path, default=DEFAULT_VOICES_FILE,
                    help=f"Local clone registry (default: {DEFAULT_PATH})")
    sub = ap.add_subparsers(dest="command", required=True)

    p_enroll = sub.add_parser("enroll", help="Enroll a reference WAV as a cloned voice")
    p_enroll.add_argument("audio", type=Path, help="Reference audio (WAV/MP3/M4A)")
    p_enroll.add_argument("--name", required=True, help="Friendly name to save the clone under")
    p_enroll.add_argument("--target-model", default=DEFAULT_VC_TARGET_MODEL,
                          help="Voice-clone synthesis model the voice is enrolled for")
    p_enroll.add_argument("--test", action="store_true", help="Synthesize a short test clip after enrolling")
    p_enroll.set_defaults(func=cmd_enroll)

    p_list = sub.add_parser("list", help="List locally-cached cloned voices")
    p_list.set_defaults(func=cmd_list)

    p_del = sub.add_parser("delete", help="Remove a cloned voice from the local registry")
    p_del.add_argument("name")
    p_del.add_argument("--server", action="store_true", help="Also delete it server-side on DashScope")
    p_del.set_defaults(func=cmd_delete)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
