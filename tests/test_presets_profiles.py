import pytest

from readalong.presets import PRESETS, get_preset
from readalong.profiles import PROFILES, get_profile
from readalong.model_registry import DEFAULT_DOWNLOADS, MODELS, select_models


# --- presets -----------------------------------------------------------------

def test_get_preset_known() -> None:
    p = get_preset("audiobook")
    assert p.name == "audiobook"
    assert p.speed > 0
    assert isinstance(p.tags_allowed, bool)


def test_get_preset_unknown_lists_choices() -> None:
    with pytest.raises(ValueError) as exc:
        get_preset("nope")
    msg = str(exc.value)
    assert "nope" in msg
    for name in PRESETS:
        assert name in msg


def test_all_presets_resolve() -> None:
    for name in PRESETS:
        assert get_preset(name).name == name


# --- profiles ----------------------------------------------------------------

def test_get_profile_known() -> None:
    prof = get_profile("qwen-voicedesign")
    assert prof.control == "instruct"
    assert prof.needs_delivery is True
    assert prof.base_voice


def test_get_profile_unknown_lists_choices() -> None:
    with pytest.raises(ValueError) as exc:
        get_profile("bogus")
    msg = str(exc.value)
    assert "bogus" in msg
    for key in PROFILES:
        assert key in msg


def test_all_profiles_resolve_and_have_format() -> None:
    for key, prof in PROFILES.items():
        assert get_profile(key) is prof
        assert prof.llm_format.strip()
        assert prof.control in {"instruct", "voice", "inline"}


# --- model registry ----------------------------------------------------------

def test_select_models_default_alias() -> None:
    specs = select_models(["default"])
    assert [s.key for s in specs] == DEFAULT_DOWNLOADS


def test_select_models_empty_is_default() -> None:
    assert [s.key for s in select_models([])] == DEFAULT_DOWNLOADS


def test_select_models_all_alias() -> None:
    specs = select_models(["all"])
    assert len(specs) == len(MODELS)
    assert {s.key for s in specs} == set(MODELS)


def test_select_models_explicit_names() -> None:
    specs = select_models(["kokoro", "qwen3-4b"])
    assert [s.key for s in specs] == ["kokoro", "qwen3-4b"]


def test_select_models_unknown_raises_with_known_list() -> None:
    with pytest.raises(ValueError) as exc:
        select_models(["kokoro", "does-not-exist"])
    msg = str(exc.value)
    assert "does-not-exist" in msg
    assert "kokoro" in msg


def test_default_downloads_are_all_valid_keys() -> None:
    for key in DEFAULT_DOWNLOADS:
        assert key in MODELS
