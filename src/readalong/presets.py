from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class Preset:
    name: str
    speed: float
    style: str
    tags_allowed: bool


PRESETS = {
    "audiobook": Preset(
        name="audiobook",
        speed=0.92,
        style="warm, clear, literary audiobook narration with restrained expression",
        tags_allowed=False,
    ),
    "calm": Preset(
        name="calm",
        speed=0.86,
        style="calm read-along narration with soft pacing and low intensity",
        tags_allowed=False,
    ),
    "expressive": Preset(
        name="expressive",
        speed=0.96,
        style="moderately expressive audiobook narration without character acting",
        tags_allowed=True,
    ),
}


def get_preset(name: str) -> Preset:
    try:
        return PRESETS[name]
    except KeyError as exc:
        names = ", ".join(sorted(PRESETS))
        raise ValueError(f"Unknown preset {name!r}. Choose one of: {names}") from exc
