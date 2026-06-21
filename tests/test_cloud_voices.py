"""Tests for the on-disk cloned-voice registry (``readalong.cloud_voices``).

Pure file I/O against a tmp path — no network. Covers the upsert/remove lifecycle,
parent-dir creation, schema stamping, and the defensive handling of a missing/corrupt or
wrong-shaped store (a convenience cache must never break synthesis).
"""

from __future__ import annotations

import json
from pathlib import Path

from readalong.cloud_voices import (
    SCHEMA,
    load_voice_map,
    load_voice_store,
    remove_voice,
    save_voice,
)


def test_load_missing_returns_skeleton(tmp_path: Path) -> None:
    store = load_voice_store(tmp_path / "absent.json")
    assert store == {"schema": SCHEMA, "voices": {}}
    assert load_voice_map(tmp_path / "absent.json") == {}


def test_save_creates_parent_dirs_and_stamps_schema(tmp_path: Path) -> None:
    p = tmp_path / "nested" / "deep" / "voices.json"
    out = save_voice("grant", "vc-1", "qwen3-tts-vc-x", source="ref.wav", path=p)
    assert out == p and p.exists()
    data = json.loads(p.read_text())
    assert data["schema"] == SCHEMA
    entry = data["voices"]["grant"]
    assert entry["voice_id"] == "vc-1"
    assert entry["model"] == "qwen3-tts-vc-x"
    assert entry["source"] == "ref.wav"
    assert entry["created"].endswith("Z")  # ISO-ish UTC stamp


def test_reenroll_overwrites_same_name(tmp_path: Path) -> None:
    p = tmp_path / "voices.json"
    save_voice("grant", "vc-old", "m1", path=p)
    save_voice("grant", "vc-new", "m2", path=p)
    voices = load_voice_map(p)
    assert len(voices) == 1
    assert voices["grant"] == voices["grant"] and voices["grant"]["voice_id"] == "vc-new"
    assert voices["grant"]["model"] == "m2"


def test_multiple_voices_coexist(tmp_path: Path) -> None:
    p = tmp_path / "voices.json"
    save_voice("grant", "vc-g", "m", path=p)
    save_voice("ada", "vc-a", "m", path=p)
    voices = load_voice_map(p)
    assert set(voices) == {"grant", "ada"}


def test_remove_voice_lifecycle(tmp_path: Path) -> None:
    p = tmp_path / "voices.json"
    save_voice("grant", "vc-g", "m", path=p)
    assert remove_voice("grant", p) is True
    assert load_voice_map(p) == {}
    # Removing again (now absent) returns False and does not raise.
    assert remove_voice("grant", p) is False


def test_remove_voice_on_missing_file_is_false(tmp_path: Path) -> None:
    # load_voice_store returns an empty skeleton for a missing file, so remove is a no-op.
    assert remove_voice("anything", tmp_path / "absent.json") is False


def test_corrupt_store_treated_as_empty(tmp_path: Path) -> None:
    p = tmp_path / "voices.json"
    p.write_text("{ not valid json", encoding="utf-8")
    assert load_voice_store(p) == {"schema": SCHEMA, "voices": {}}
    assert load_voice_map(p) == {}


def test_wrong_shape_store_treated_as_empty(tmp_path: Path) -> None:
    # A JSON file whose "voices" isn't a dict (e.g. a list) must be ignored, not crash.
    p = tmp_path / "voices.json"
    p.write_text(json.dumps({"schema": SCHEMA, "voices": ["oops"]}), encoding="utf-8")
    assert load_voice_map(p) == {}
    # Top-level not a dict either.
    p.write_text(json.dumps(["completely", "wrong"]), encoding="utf-8")
    assert load_voice_map(p) == {}


def test_save_preserves_unrelated_existing_entries(tmp_path: Path) -> None:
    # Saving a new voice must not drop a previously-saved one (upsert, not replace).
    p = tmp_path / "voices.json"
    save_voice("first", "vc-1", "m", path=p)
    save_voice("second", "vc-2", "m", path=p)
    voices = load_voice_map(p)
    assert voices["first"]["voice_id"] == "vc-1"
    assert voices["second"]["voice_id"] == "vc-2"
