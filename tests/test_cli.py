import json
from pathlib import Path

import pytest

from readalong.cli import main, slugify


def test_sample_sync_matches_manifest(tmp_path: Path) -> None:
    out = tmp_path / "samples"
    rc = main([
        "sample",
        "--out", str(out),
        "--tts-backend", "debug",
        "--voices", "alice,bob,carol",
        "--text", "Call me Ishmael. The sea was calm.",
    ])
    assert rc == 0

    manifest = json.loads((out / "manifest.json").read_text())
    sync = json.loads((out / "sync.json").read_text())

    # Every rendered voice appears in both files, and they agree.
    assert len(manifest) == 3
    assert len(sync["segments"]) == len(manifest)
    assert [m["title"] for m in manifest] == [s["title"] for s in sync["segments"]]
    # sync timeline is monotonic and ends at the reported duration
    ends = [s["end"] for s in sync["segments"]]
    assert ends == sorted(ends)
    assert abs(sync["duration"] - ends[-1]) < 1e-6


def test_render_sentence_sync_roundtrip(tmp_path: Path) -> None:
    book = tmp_path / "book.txt"
    book.write_text(
        "CHAPTER 1\n\nCall me Ishmael. I sailed the watery world.\n\n"
        "It is a way I have of driving off the spleen.\n",
        encoding="utf-8",
    )
    out = tmp_path / "out"
    rc = main([
        "render", str(book),
        "--out", str(out),
        "--tts-backend", "debug",
        "--sync-unit", "sentence",
    ])
    assert rc == 0

    manifest = json.loads((out / "manifest.json").read_text())
    sync = json.loads((out / "sync.json").read_text())
    assert manifest, "expected at least one rendered segment"
    assert len(sync["segments"]) == len(manifest)
    for seg in sync["segments"]:
        assert Path(seg["audio"]).exists()
        assert seg["display_text"].strip()


def test_sample_empty_voices_clear_error(tmp_path: Path, capsys) -> None:
    # Regression: an all-whitespace --voices used to crash with a confusing
    # "manifest.json not found" instead of a clear validation error.
    rc = main([
        "sample",
        "--out", str(tmp_path / "s"),
        "--tts-backend", "debug",
        "--voices", "  ,  ",
        "--text", "Hi there.",
    ])
    assert rc == 1
    assert "voices" in capsys.readouterr().err.lower()


def test_render_missing_input_exit_code(tmp_path: Path, capsys) -> None:
    rc = main([
        "render", str(tmp_path / "does-not-exist.txt"),
        "--out", str(tmp_path / "out"),
        "--tts-backend", "debug",
    ])
    assert rc == 1
    assert "error:" in capsys.readouterr().err.lower()


def test_render_part_index_out_of_range(tmp_path: Path, capsys) -> None:
    book = tmp_path / "book.txt"
    book.write_text("CHAPTER 1\n\nOnly one part here.\n", encoding="utf-8")
    rc = main([
        "prepare", str(book),
        "--out", str(tmp_path / "p"),
        "--part", "9",
        "--llm", "none",
    ])
    assert rc == 1
    assert "part" in capsys.readouterr().err.lower()


def test_slugify_edge_cases() -> None:
    assert slugify("Chapter 1: The Beginning") == "chapter-1-the-beginning"
    assert slugify("!!!") == "part"          # no alnum -> fallback
    assert slugify("") == "part"
    assert slugify("---a---") == "a"          # leading/trailing separators stripped
    assert len(slugify("x" * 200)) <= 80      # length-capped
