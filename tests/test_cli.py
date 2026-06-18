import json
from pathlib import Path

from readalong.cli import main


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
