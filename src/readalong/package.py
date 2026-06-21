"""Assemble a self-contained read-along package (schema `readalong/2`).

The whole book becomes exactly **two files** the tvOS app imports:

    <Title>.wav     one combined audio for the entire book
    readalong.json  metadata + every chapter's timing inline

`readalong.json` (v2) embeds the timeline so no separate `sync.json` files are
needed. Each chapter carries its segments (0-based within the chapter) plus a
`start` offset into the combined audio, so the app keeps per-chapter navigation
while playing a single file.

```json
{
  "schema": "readalong/2",
  "title": "East of Eden", "author": "John Steinbeck",
  "model": "Qwen3-TTS 1.7B VoiceDesign", "voice": "Warm mature literary narrator",
  "accent": "#65D1FF", "audio": "EastOfEden.wav", "duration": 1546.46,
  "chapters": [
    {"title": "Chapter 1", "start": 0.0, "duration": 782.58,
     "segments": [{"start": 0.0, "end": 28.36, "text": "..."}, ...]},
    {"title": "Chapter 2", "start": 782.58, "duration": 763.88, "segments": [...]}
  ]
}
```
"""

from __future__ import annotations

import json
import re
from pathlib import Path

from .audio import concat_wavs, wav_duration


def slug(text: str) -> str:
    out = "".join(c if c.isalnum() else " " for c in text).title().replace(" ", "")
    return out or "Book"


def chapter_title_from_dir(d: Path) -> str:
    m = re.search(r"(\d+)", d.name)
    return f"Chapter {int(m.group(1))}" if m else d.name


def _chapter_sort_key(d: Path) -> tuple[int, int, str]:
    """Order chapter dirs numerically, not lexicographically.

    Plain ``sorted()`` on names puts ``ch10`` before ``ch2`` (string order), which would
    shuffle the combined audiobook into the wrong chapter order whenever folders aren't
    zero-padded. Sort by the embedded number first (named like ``chapter_title_from_dir``),
    keeping numberless dirs after numbered ones, then by name for stable ties.
    """
    m = re.search(r"(\d+)", d.name)
    return (0, int(m.group(1)), d.name) if m else (1, 0, d.name)


def assemble_package(
    chapters: list[tuple[Path, str]],
    out_dir: Path,
    *,
    title: str,
    author: str,
    model: str,
    voice: str,
    accent: str = "#65D1FF",
    audio_name: str | None = None,
) -> Path:
    """Combine per-chapter render outputs (each a folder with book.wav + sync.json)
    into a 2-file v2 package. `chapters` is a list of (chapter_dir, chapter_title)."""
    if not chapters:
        raise ValueError("no chapters to package")
    out_dir.mkdir(parents=True, exist_ok=True)
    audio_name = audio_name or f"{slug(title)}.wav"

    # 1) one combined audio for the whole book
    wavs = [d / "book.wav" for d, _ in chapters]
    for w in wavs:
        if not w.exists():
            raise FileNotFoundError(f"missing chapter audio: {w}")
    concat_wavs(wavs, out_dir / audio_name)

    # 2) inline timeline, one chapter at a time, with a running offset into the audio
    out_chapters = []
    offset = 0.0
    for (chapter_dir, ch_title), wav in zip(chapters, wavs):
        sync = json.loads((chapter_dir / "sync.json").read_text())
        segments = [
            {"start": round(float(s["start"]), 3),
             "end": round(float(s["end"]), 3),
             "text": (s.get("display_text") or s.get("text") or "").strip()}
            for s in sync.get("segments", [])
        ]
        # The offset/duration must track the *actual* combined audio (built from these WAVs),
        # not sync.json's reported duration — the latter is a sum of per-segment values each
        # rounded to 3 places, so it drifts from the real waveform and de-syncs later chapters.
        dur = wav_duration(wav)
        out_chapters.append({
            "title": ch_title,
            "start": round(offset, 3),
            "duration": round(dur, 3),
            "segments": segments,
        })
        offset += dur

    manifest = {
        "schema": "readalong/2",
        "title": title,
        "author": author,
        "model": model,
        "voice": voice,
        "accent": accent,
        "audio": audio_name,
        "duration": round(offset, 3),
        "chapters": out_chapters,
    }
    (out_dir / "readalong.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return out_dir


def discover_chapter_dirs(root: Path) -> list[tuple[Path, str]]:
    """Find rendered chapter folders under `root` (chNN with book.wav + sync.json),
    sorted, returning (dir, derived title)."""
    dirs = sorted((d for d in root.glob("ch*")
                   if d.is_dir() and (d / "book.wav").exists() and (d / "sync.json").exists()),
                  key=_chapter_sort_key)
    return [(d, chapter_title_from_dir(d)) for d in dirs]
