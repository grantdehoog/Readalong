"""Per-model voice profiles.

Each TTS model has its own way of being controlled and its own "tagging" system,
so the LLM judge needs model-specific instructions. A profile bundles:

- how the model is driven (``control``): a per-chunk ``instruct`` directive
  (Qwen3-TTS VoiceDesign / CustomVoice), a fixed named ``voice`` (Kokoro, Qwen
  Base), or ``inline`` markup embedded in the text (Higgs).
- ``base_voice``: the default voice id or voice-design description.
- ``needs_delivery``: whether the judge should emit a per-chunk ``@delivery:``
  note (only useful for instruct-style models, where it is merged into the
  instruct so each paragraph gets its own restrained emotion/pacing).
- ``llm_format``: the model-specific block injected into the judge prompt telling
  it exactly how to format/tag text for this model.

This is the mechanism behind "each voice model has a different tagging system."
"""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class VoiceProfile:
    key: str
    name: str
    backend: str          # readalong TTS backend: "mlx-server" | "kokoro" | "openai-speech"
    control: str          # "instruct" | "voice" | "inline"
    base_voice: str
    needs_delivery: bool
    llm_format: str


# --- model-specific judge instructions ---------------------------------------

_QWEN_VOICEDESIGN_FORMAT = """\
This model (Qwen3-TTS VoiceDesign) is steered by the per-chunk `@delivery:` note, and reads any
bracket/markup in the PROSE literally. So:
- Make each `@delivery:` note meaningful and specific to that paragraph's mood/pacing.
- Keep the prose itself CLEAN — no SSML, no [tags], no asterisks, no stage directions, no markup."""

_PLAIN_FORMAT = """\
This model reads plain text and pronounces any bracket/markup LITERALLY.
- Keep the prose CLEAN — no tags, SSML, asterisks, or stage directions.
- This model ignores delivery notes, so just write `@delivery: narration` for every chunk."""

_HIGGS_FORMAT = """\
This model (Higgs) supports sparse inline expression tags inside the prose. Use them rarely, only
at clear emotional turns, never every paragraph:
  <|emotion:contemplation|> <|emotion:sadness|> <|emotion:tension|> <|emotion:warmth|>
  <|prosody:pause|> <|prosody:long_pause|> <|prosody:speed_slow|>
- Place tags at sentence/paragraph boundaries within the prose.
- This model ignores delivery notes, so just write `@delivery: narration` for every chunk."""


PROFILES = {
    "qwen-voicedesign": VoiceProfile(
        key="qwen-voicedesign",
        name="Qwen3-TTS 1.7B VoiceDesign",
        backend="mlx-server",
        control="instruct",
        base_voice="warm mature literary audiobook narrator, restrained, reflective, clear",
        needs_delivery=True,
        llm_format=_QWEN_VOICEDESIGN_FORMAT,
    ),
    "qwen-named": VoiceProfile(
        key="qwen-named",
        name="Qwen3-TTS 0.6B (named voices)",
        backend="mlx-server",
        control="voice",
        base_voice="Ethan",
        needs_delivery=False,
        llm_format=_PLAIN_FORMAT,
    ),
    "kokoro": VoiceProfile(
        key="kokoro",
        name="Kokoro 82M",
        backend="kokoro",
        control="voice",
        base_voice="af_heart",
        needs_delivery=False,
        llm_format=_PLAIN_FORMAT,
    ),
    "higgs": VoiceProfile(
        key="higgs",
        name="Higgs Audio v3",
        backend="openai-speech",
        control="inline",
        base_voice="narrator",
        needs_delivery=False,
        llm_format=_HIGGS_FORMAT,
    ),
}


def get_profile(key: str) -> VoiceProfile:
    try:
        return PROFILES[key]
    except KeyError as exc:
        names = ", ".join(sorted(PROFILES))
        raise ValueError(f"Unknown voice profile {key!r}. Choose one of: {names}") from exc
