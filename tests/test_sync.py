from pathlib import Path

from readalong.chunking import TextPart
from readalong.sync import build_sync, subdivide_parts, _merge_short_leaders


def _manifest_item(index, title, duration, text_path, wav="a.wav"):
    return {
        "index": index,
        "title": title,
        "duration_seconds": duration,
        "text": str(text_path),
        "wav": wav,
    }


def test_build_sync_empty_manifest() -> None:
    out = build_sync([])
    assert out == {"version": 1, "duration": 0.0, "segments": []}


def test_build_sync_cumulative_timeline(tmp_path: Path) -> None:
    t1 = tmp_path / "1.txt"
    t2 = tmp_path / "2.txt"
    t1.write_text("Hello world.", encoding="utf-8")
    t2.write_text("Second segment.", encoding="utf-8")
    manifest = [
        _manifest_item(1, "one", 1.5, t1),
        _manifest_item(2, "two", 2.25, t2),
    ]
    sync = build_sync(manifest)
    segs = sync["segments"]
    assert [s["start"] for s in segs] == [0.0, 1.5]
    assert [s["end"] for s in segs] == [1.5, 3.75]
    assert [s["duration"] for s in segs] == [1.5, 2.25]
    assert sync["duration"] == 3.75
    # display_text is read from the text file; `text` keeps the path
    assert segs[0]["display_text"] == "Hello world."
    assert segs[0]["text"] == str(t1)


def test_build_sync_monotonic_and_no_gaps(tmp_path: Path) -> None:
    items = []
    for i in range(1, 6):
        p = tmp_path / f"{i}.txt"
        p.write_text(f"seg {i}", encoding="utf-8")
        items.append(_manifest_item(i, f"s{i}", 0.333, p))
    sync = build_sync(items)
    ends = [s["end"] for s in sync["segments"]]
    starts = [s["start"] for s in sync["segments"]]
    assert ends == sorted(ends)
    # each segment starts exactly where the previous ended (no gaps/overlap)
    for prev, nxt in zip(ends[:-1], starts[1:]):
        assert prev == nxt


def test_build_sync_missing_text_file_empty_display(tmp_path: Path) -> None:
    missing = tmp_path / "nope.txt"
    sync = build_sync([_manifest_item(1, "one", 1.0, missing)])
    assert sync["segments"][0]["display_text"] == ""


def test_subdivide_parts_part_is_passthrough() -> None:
    parts = [TextPart(index=1, title="Chapter 1", text="A. B.")]
    assert subdivide_parts(parts, "part") == parts


def test_subdivide_parts_paragraph_reindexes() -> None:
    text = (
        "First paragraph long enough to stand alone as its own readable chunk here.\n\n"
        "Second paragraph also long enough to stand alone as its own readable chunk."
    )
    parts = [TextPart(index=1, title="Chapter 1", text=text)]
    out = subdivide_parts(parts, "paragraph")
    assert len(out) == 2
    assert [p.index for p in out] == [1, 2]
    assert out[0].title == "Chapter 1 paragraph 1"
    assert out[1].title == "Chapter 1 paragraph 2"


def test_subdivide_parts_sentence_splits_long_paragraph() -> None:
    text = (
        "This is the first reasonably long sentence in the paragraph that exceeds the merge floor. "
        "This is the second reasonably long sentence in the paragraph that also exceeds it."
    )
    parts = [TextPart(index=1, title="Ch", text=text)]
    out = subdivide_parts(parts, "sentence")
    assert len(out) == 2
    assert all(p.text for p in out)
    assert [p.index for p in out] == [1, 2]


def test_subdivide_parts_global_reindex_across_parts() -> None:
    p1 = TextPart(index=1, title="Ch1", text="Long enough paragraph one to survive the short-leader merge step intact here.")
    p2 = TextPart(index=2, title="Ch2", text="Long enough paragraph two to survive the short-leader merge step intact here.")
    out = subdivide_parts([p1, p2], "paragraph")
    # indices are globally sequential, not per-source-part
    assert [p.index for p in out] == list(range(1, len(out) + 1))


def test_merge_short_leaders_combines_tiny_chunks() -> None:
    chunks = ["Hi.", "Yo.", "A sufficiently long trailing chunk that exceeds the minimum character floor."]
    out = _merge_short_leaders(chunks, min_chars=48)
    assert len(out) == 1
    assert out[0].startswith("Hi.")


def test_merge_short_leaders_all_short_keeps_text() -> None:
    out = _merge_short_leaders(["A.", "B.", "C."], min_chars=48)
    assert out == ["A.\n\nB.\n\nC."]


def test_merge_short_leaders_single_chunk_untouched() -> None:
    assert _merge_short_leaders(["only one"], min_chars=48) == ["only one"]
