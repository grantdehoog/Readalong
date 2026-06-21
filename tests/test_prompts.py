"""Tests for the prompt templates (`readalong.prompts`).

Pure string templates — no model, no network. The risk these guard against is a latent
KeyError/IndexError at runtime: `llm.py` fills these templates with `str.format(...)`, so a
template that grows a stray `{placeholder}` (or loses one a caller still passes) blows up
mid-render. We extract each template's `{field}` names with `string.Formatter` and pin them
to exactly what the call sites in `llm.py` supply, and check the markup-mode/profile wiring.
"""

from __future__ import annotations

import string

import pytest

from readalong import prompts
from readalong.profiles import PROFILES, get_profile


def _fields(template: str) -> set[str]:
    """Named replacement fields in a format string (ignores literal text / positional)."""
    return {
        fname
        for _, fname, _, _ in string.Formatter().parse(template)
        if fname  # skip literal segments (fname is None) and any positional ({})
    }


# --- placeholder contracts (must match the kwargs passed in llm.py) ----------------


def test_user_prompt_fields() -> None:
    assert _fields(prompts.USER_PROMPT) == {"style", "tags_allowed", "text"}


def test_narration_user_prompt_fields() -> None:
    assert _fields(prompts.NARRATION_USER_PROMPT) == {
        "target_tts", "markup_mode", "style", "context", "markup_rules", "text",
    }


def test_judge_system_prompt_only_takes_llm_format() -> None:
    assert _fields(prompts.JUDGE_SYSTEM_PROMPT) == {"llm_format"}


def test_judge_user_prompt_fields() -> None:
    assert _fields(prompts.JUDGE_USER_PROMPT) == {"style", "text"}


def test_plain_system_prompts_have_no_placeholders() -> None:
    # System prompts that are NOT .format()-ed (or only contain literal braces) must not
    # carry accidental replacement fields, or formatting a sibling would surprise.
    assert _fields(prompts.SYSTEM_PROMPT) == set()
    assert _fields(prompts.NARRATION_SYSTEM_PROMPT) == set()


# --- the templates actually format with their documented kwargs --------------------


def test_user_prompt_formats() -> None:
    out = prompts.USER_PROMPT.format(style="warm", tags_allowed="yes", text="Hello.")
    assert "warm" in out and "Hello." in out


def test_narration_user_prompt_formats() -> None:
    out = prompts.NARRATION_USER_PROMPT.format(
        target_tts="kokoro", markup_mode="plain", style="calm",
        context="None.", markup_rules="- rule", text="Body.",
    )
    assert "kokoro" in out and "Body." in out


def test_judge_system_prompt_embeds_profile_format() -> None:
    prof = get_profile("qwen-voicedesign")
    out = prompts.JUDGE_SYSTEM_PROMPT.format(llm_format=prof.llm_format)
    assert prof.llm_format in out
    assert "{llm_format}" not in out  # the placeholder was consumed


def test_judge_system_prompt_formats_for_every_profile() -> None:
    # Every profile's llm_format must slot into the judge prompt without a stray brace error.
    for key in PROFILES:
        prof = get_profile(key)
        out = prompts.JUDGE_SYSTEM_PROMPT.format(llm_format=prof.llm_format)
        assert prof.llm_format in out


# --- markup rules ------------------------------------------------------------------


def test_markup_rules_known_modes_present() -> None:
    # The CLI advertises these markup modes; each must have a non-empty rule block.
    for mode in ("plain", "ssml-lite", "higgs", "qwen-voiceplan", "tts-script"):
        assert mode in prompts.MARKUP_RULES
        assert prompts.MARKUP_RULES[mode].strip()


def test_markup_rules_values_are_strings() -> None:
    for mode, rule in prompts.MARKUP_RULES.items():
        assert isinstance(mode, str) and isinstance(rule, str) and rule.strip()


def test_every_markup_rule_is_safe_as_a_format_value() -> None:
    # markup_rules is passed as a *value* into NARRATION_USER_PROMPT.format(markup_rules=...).
    # Substituted values are not re-parsed, so even rules containing literal JSON braces
    # (e.g. qwen-voiceplan) must slot in without raising. This pins the real usage.
    for mode, rule in prompts.MARKUP_RULES.items():
        out = prompts.NARRATION_USER_PROMPT.format(
            target_tts="qwen", markup_mode=mode, style="calm",
            context="None.", markup_rules=rule, text="Body.",
        )
        assert rule in out  # the rule block landed verbatim, braces and all


def test_chunk_delimiter_is_distinctive() -> None:
    # Used to split multi-chunk LLM output; must be an unmistakable, non-empty marker.
    assert prompts.CHUNK_DELIMITER.strip() == prompts.CHUNK_DELIMITER
    assert len(prompts.CHUNK_DELIMITER) >= 5


def test_markup_rules_unknown_mode_raises_keyerror() -> None:
    # llm.py does MARKUP_RULES[markup_mode]; an unknown mode is a KeyError by design.
    with pytest.raises(KeyError):
        _ = prompts.MARKUP_RULES["does-not-exist"]
