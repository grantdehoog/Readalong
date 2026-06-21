#!/usr/bin/env python3
"""Empirically verify the DashScope cloud backend with TINY, cheap calls.

Run this once to confirm the account can do (a) text-to-speech and (b) Qwen chat
(the LLM judge), and to print the verified model ids / voices / formats. Every call
uses inputs under ~30 characters to keep cost negligible. Nothing prints the API key.

    .venv314/bin/python scripts/cloud_verify.py [--tts] [--llm] [--enroll] [--all]

With no flags it runs --tts and --llm. --enroll additionally exercises voice cloning
(one extra synthesis to make a reference clip, one enrollment, one clone synthesis).
Saves any audio under out/cloud-test/.
"""

from __future__ import annotations

import argparse
import sys
import time
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))

from readalong.cloud_config import load_cloud_config  # noqa: E402
from readalong.cloud_tts import (  # noqa: E402
    CloudTtsClient,
    VoiceEnrollmentClient,
    DEFAULT_TTS_MODEL,
    DEFAULT_VOICE,
)

OUT = ROOT / "out" / "cloud-test"
TINY_TEXT = "Hello from Readalong."  # 21 chars — keep cost tiny


def _wav_info(path: Path) -> str:
    with wave.open(str(path), "rb") as w:
        dur = w.getnframes() / float(w.getframerate())
        return (f"{path.name}: {len(path.read_bytes())} bytes, {dur:.2f}s, "
                f"{w.getframerate()}Hz, {w.getsampwidth()*8}-bit, {w.getnchannels()}ch")


def verify_tts(cfg, model: str, voice: str) -> Path:
    print(f"\n=== TTS: model={model} voice={voice} text={TINY_TEXT!r} ({len(TINY_TEXT)} chars) ===")
    client = CloudTtsClient(config=cfg, model=model)
    t = time.time()
    audio = client.synthesize(TINY_TEXT, voice=voice)
    dt = time.time() - t
    OUT.mkdir(parents=True, exist_ok=True)
    path = OUT / f"tts_{model}_{voice}.wav"
    path.write_bytes(audio)
    print(f"  OK in {dt:.1f}s  ->  {_wav_info(path)}")
    return path


def verify_llm(cfg, model: str) -> None:
    import requests

    print(f"\n=== LLM chat: model={model} (one tiny request) ===")
    payload = {
        "model": model,
        "messages": [{"role": "user", "content": "Reply with the single word: ok"}],
        "max_tokens": 8,
        "temperature": 0,
    }
    t = time.time()
    resp = requests.post(cfg.chat_url(), json=payload, headers=cfg.auth_headers(), timeout=60)
    dt = time.time() - t
    if resp.status_code != 200:
        print(f"  FAILED (HTTP {resp.status_code}): {resp.text[:200]}")
        return
    # A 200 with an unexpected body shape must report cleanly, not raise a traceback.
    try:
        data = resp.json()
        content = data["choices"][0]["message"].get("content")
    except (ValueError, KeyError, IndexError, TypeError) as exc:
        print(f"  FAILED: unexpected response shape ({exc}): {resp.text[:200]}")
        return
    usage = data.get("usage", {})
    print(f"  OK in {dt:.1f}s  content={content!r}  usage={usage}")


def verify_enroll(cfg, tts_model: str) -> None:
    print("\n=== Voice cloning: enroll a reference clip, then synthesize with the clone ===")
    # 1) make a short reference clip cheaply (a single sentence ~ a few seconds).
    ref_text = "This is a short reference recording for voice cloning."  # ~53 chars
    print(f"  making reference clip ({len(ref_text)} chars) ...")
    ref_audio = CloudTtsClient(config=cfg, model=tts_model).synthesize(ref_text, voice="Cherry")
    OUT.mkdir(parents=True, exist_ok=True)
    ref_path = OUT / "clone_reference.wav"
    ref_path.write_bytes(ref_audio)
    print(f"  reference: {_wav_info(ref_path)}")

    enroller = VoiceEnrollmentClient(config=cfg)
    try:
        t = time.time()
        voice_id = enroller.enroll(ref_audio, preferred_name="ratest")
        print(f"  enrolled in {time.time()-t:.1f}s  ->  voice_id={voice_id!r} "
              f"(target_model={enroller.target_model})")
    except Exception as exc:  # noqa: BLE001 - we want to report the exact limitation
        print(f"  ENROLLMENT NOT AVAILABLE on this account/plan: {exc}")
        print(f"  (Targeted endpoint: {cfg.enrollment_url()} model=qwen-voice-enrollment)")
        return

    # 3) synthesize with the cloned voice on the matching VC model.
    clone = CloudTtsClient(config=cfg, model=enroller.target_model)
    audio = clone.synthesize(TINY_TEXT, voice=voice_id)
    out_path = OUT / "clone_synthesis.wav"
    out_path.write_bytes(audio)
    print(f"  cloned-voice synthesis: {_wav_info(out_path)}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--tts", action="store_true")
    ap.add_argument("--llm", action="store_true")
    ap.add_argument("--enroll", action="store_true")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--tts-model", default=DEFAULT_TTS_MODEL)
    ap.add_argument("--voice", default=DEFAULT_VOICE)
    ap.add_argument("--llm-model", default="qwen-plus")
    args = ap.parse_args()

    # Default: tts + llm.
    do_tts = args.tts or args.all or not (args.tts or args.llm or args.enroll)
    do_llm = args.llm or args.all or not (args.tts or args.llm or args.enroll)
    do_enroll = args.enroll or args.all

    cfg = load_cloud_config()
    print(f"Loaded config. host={cfg.host}  workspace={cfg.workspace_id}")
    print(f"  tts_url={cfg.tts_url()}")
    print(f"  chat_url={cfg.chat_url()}")

    if do_tts:
        verify_tts(cfg, args.tts_model, args.voice)
    if do_llm:
        verify_llm(cfg, args.llm_model)
    if do_enroll:
        verify_enroll(cfg, args.tts_model)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
