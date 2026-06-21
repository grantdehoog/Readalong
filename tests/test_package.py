import json
import wave
from pathlib import Path

import pytest

from readalong.audio import wav_duration
from readalong.package import (
    assemble_package,
    chapter_title_from_dir,
    discover_chapter_dirs,
    slug,
)

SR = 24000


def _write_wav(path: Path, seconds: float) -> None:
    n = int(seconds * SR)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(b"\x00\x00" * n)


def _make_chapter(d: Path, seconds: float, reported_duration: float | None = None) -> None:
    """A rendered chapter folder: book.wav + sync.json. `reported_duration` lets the
    sync.json deliberately disagree with the real WAV to exercise drift handling."""
    d.mkdir(parents=True, exist_ok=True)
    _write_wav(d / "book.wav", seconds)
    rep = reported_duration if reported_duration is not None else seconds
    sync = {
        "version": 1,
        "duration": rep,
        "segments": [{"start": 0.0, "end": rep, "text": str(d), "display_text": f"text {d.name}"}],
    }
    (d / "sync.json").write_text(json.dumps(sync))


def test_slug_basic_and_fallback() -> None:
    assert slug("East of Eden") == "EastOfEden"
    assert slug("!!!") == "Book"
    assert slug("") == "Book"


def test_chapter_title_from_dir() -> None:
    assert chapter_title_from_dir(Path("ch07")) == "Chapter 7"
    assert chapter_title_from_dir(Path("ch10")) == "Chapter 10"
    assert chapter_title_from_dir(Path("intro")) == "intro"


def test_package_offsets_track_real_audio_not_sync_duration(tmp_path: Path) -> None:
    """Regression: chapter `start` offsets and total `duration` must follow the actual
    combined WAV, not sync.json's reported (rounded-sum) duration, or later chapters
    de-sync in the single-file player."""
    chapters = []
    for i in range(1, 4):
        d = tmp_path / f"ch{i:02d}"
        # real audio is 10+i s, but sync.json claims +0.05s more each (accumulated rounding)
        _make_chapter(d, 10.0 + i, reported_duration=10.0 + i + 0.05)
        chapters.append((d, f"Chapter {i}"))

    out = assemble_package(chapters, tmp_path / "pkg", title="T", author="", model="m", voice="v")
    manifest = json.loads((out / "readalong.json").read_text())

    combined = wav_duration(out / manifest["audio"])
    # total duration equals the real combined audio (no drift)
    assert manifest["duration"] == round(combined, 3)
    # each chapter start equals the cumulative real audio offset
    expected_offset = 0.0
    for ch, (d, _) in zip(manifest["chapters"], chapters):
        assert ch["start"] == round(expected_offset, 3)
        expected_offset += wav_duration(d / "book.wav")
    # and the last chapter's start is NOT the drifted sync-based value
    assert manifest["chapters"][-1]["start"] == 23.0


def test_package_schema_and_fields(tmp_path: Path) -> None:
    d1 = tmp_path / "ch01"
    d2 = tmp_path / "ch02"
    _make_chapter(d1, 1.0)
    _make_chapter(d2, 2.0)
    out = assemble_package(
        [(d1, "Chapter 1"), (d2, "Chapter 2")],
        tmp_path / "pkg",
        title="My Book",
        author="A",
        model="model-x",
        voice="voice-y",
        accent="#FFFFFF",
    )
    manifest = json.loads((out / "readalong.json").read_text())
    assert manifest["schema"] == "readalong/2"
    assert manifest["title"] == "My Book"
    assert manifest["audio"] == "MyBook.wav"
    assert (out / "MyBook.wav").exists()
    # segment text comes from display_text, not the file-path `text` field
    assert manifest["chapters"][0]["segments"][0]["text"] == "text ch01"


def test_package_requires_chapters(tmp_path: Path) -> None:
    with pytest.raises(ValueError):
        assemble_package([], tmp_path / "pkg", title="T", author="", model="m", voice="v")


def test_package_missing_chapter_audio_raises(tmp_path: Path) -> None:
    d = tmp_path / "ch01"
    d.mkdir()
    (d / "sync.json").write_text(json.dumps({"version": 1, "duration": 1.0, "segments": []}))
    # no book.wav
    with pytest.raises(FileNotFoundError):
        assemble_package([(d, "Chapter 1")], tmp_path / "pkg", title="T", author="", model="m", voice="v")


def test_discover_chapter_dirs_numeric_order(tmp_path: Path) -> None:
    """Regression: non-zero-padded chapter folders must sort numerically (ch2 before
    ch10), not lexicographically."""
    for i in [1, 2, 9, 10, 11]:
        _make_chapter(tmp_path / f"ch{i}", 0.1)
    found = discover_chapter_dirs(tmp_path)
    assert [d.name for d, _ in found] == ["ch1", "ch2", "ch9", "ch10", "ch11"]
    assert [t for _, t in found] == ["Chapter 1", "Chapter 2", "Chapter 9", "Chapter 10", "Chapter 11"]


def test_discover_chapter_dirs_padded_and_numberless(tmp_path: Path) -> None:
    for name in ["ch01", "ch02", "ch10"]:
        _make_chapter(tmp_path / name, 0.1)
    _make_chapter(tmp_path / "chExtra", 0.1)  # numberless -> sorted last
    found = discover_chapter_dirs(tmp_path)
    assert [d.name for d, _ in found] == ["ch01", "ch02", "ch10", "chExtra"]


def test_discover_skips_incomplete_dirs(tmp_path: Path) -> None:
    _make_chapter(tmp_path / "ch01", 0.1)
    # a ch dir missing sync.json is not a rendered chapter
    incomplete = tmp_path / "ch02"
    incomplete.mkdir()
    _write_wav(incomplete / "book.wav", 0.1)
    found = discover_chapter_dirs(tmp_path)
    assert [d.name for d, _ in found] == ["ch01"]


def test_package_end_to_end_order_via_discover(tmp_path: Path) -> None:
    """Full path: discover unpadded chapters then assemble; combined audio and offsets
    follow numeric chapter order."""
    durations = {1: 1.0, 2: 2.0, 10: 0.5}
    for i, secs in durations.items():
        _make_chapter(tmp_path / f"ch{i}", secs)
    chapters = discover_chapter_dirs(tmp_path)
    out = assemble_package(chapters, tmp_path / "pkg", title="B", author="", model="m", voice="v")
    manifest = json.loads((out / "readalong.json").read_text())
    titles = [c["title"] for c in manifest["chapters"]]
    assert titles == ["Chapter 1", "Chapter 2", "Chapter 10"]
    # offsets: 0, 1.0, 3.0
    assert [c["start"] for c in manifest["chapters"]] == [0.0, 1.0, 3.0]
