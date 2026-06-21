"""Tests for the model registry (`readalong.model_registry`).

Pure data + lookup logic — no downloads, no network. Complements the lighter coverage in
test_presets_profiles.py by pinning the registry's structural invariants (so a bad edit to
MODELS is caught) and the exact behavior download_models.py relies on (alias resolution,
ordering, the repo_id -> local-dir mapping).
"""

from __future__ import annotations

import pytest

from readalong.model_registry import (
    DEFAULT_DOWNLOADS,
    MODELS,
    ModelSpec,
    select_models,
)


# --- structural invariants ---------------------------------------------------------


def test_every_spec_is_well_formed() -> None:
    for key, spec in MODELS.items():
        assert isinstance(spec, ModelSpec)
        assert spec.key == key  # the dict key matches the spec's own key
        assert "/" in spec.repo_id  # HF repo ids are "org/name"
        assert spec.kind in {"tts", "llm"}
        assert spec.size_hint and spec.use  # human-facing fields are populated


def test_repo_ids_are_unique() -> None:
    repo_ids = [s.repo_id for s in MODELS.values()]
    assert len(repo_ids) == len(set(repo_ids))


def test_registry_has_both_tts_and_llm_models() -> None:
    kinds = {s.kind for s in MODELS.values()}
    assert {"tts", "llm"} <= kinds


def test_modelspec_is_frozen() -> None:
    spec = next(iter(MODELS.values()))
    with pytest.raises(Exception):  # dataclass(frozen=True) -> FrozenInstanceError
        spec.key = "mutated"  # type: ignore[misc]


# --- select_models behavior (what download_models.py drives) -----------------------


def test_select_default_and_empty_and_none_like() -> None:
    assert [s.key for s in select_models(["default"])] == DEFAULT_DOWNLOADS
    assert [s.key for s in select_models([])] == DEFAULT_DOWNLOADS


def test_select_all_returns_every_model_once() -> None:
    specs = select_models(["all"])
    assert {s.key for s in specs} == set(MODELS)
    assert len(specs) == len(MODELS)


def test_select_preserves_caller_order() -> None:
    order = ["qwen3-4b", "kokoro", "qwen3-tts-06b"]
    assert [s.key for s in select_models(order)] == order


def test_select_allows_duplicate_names() -> None:
    # No dedup is promised; a repeated name yields a repeated spec (download_models would
    # just re-fetch into the same dir). Lock the current behavior.
    specs = select_models(["kokoro", "kokoro"])
    assert [s.key for s in specs] == ["kokoro", "kokoro"]


def test_select_unknown_raises_listing_known() -> None:
    with pytest.raises(ValueError) as exc:
        select_models(["kokoro", "totally-bogus"])
    msg = str(exc.value)
    assert "totally-bogus" in msg
    # The error lists the known keys (sorted) to help the user.
    for key in MODELS:
        assert key in msg


def test_default_downloads_subset_of_models_and_no_dupes() -> None:
    assert len(DEFAULT_DOWNLOADS) == len(set(DEFAULT_DOWNLOADS))
    for key in DEFAULT_DOWNLOADS:
        assert key in MODELS


# --- the repo_id -> local directory mapping download_models.py performs -------------


def test_repo_id_to_local_dirname_has_no_path_separators() -> None:
    # download_models.py computes:  target = out / repo_id.replace("/", "__")
    # That must never contain a path separator (which would escape `out/`).
    for spec in MODELS.values():
        dirname = spec.repo_id.replace("/", "__")
        assert "/" not in dirname
        assert ".." not in dirname  # registry is fixed; no traversal sneaks in
        assert "__" in dirname  # org and name joined
