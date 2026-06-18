from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class ModelSpec:
    key: str
    repo_id: str
    kind: str
    size_hint: str
    use: str


MODELS: dict[str, ModelSpec] = {
    "kokoro": ModelSpec(
        key="kokoro",
        repo_id="hexgrad/Kokoro-82M",
        kind="tts",
        size_hint="small",
        use="Fast local draft/final TTS with many voices.",
    ),
    "kokoro-mlx": ModelSpec(
        key="kokoro-mlx",
        repo_id="mlx-community/Kokoro-82M-bf16",
        kind="tts",
        size_hint="small",
        use="Apple Silicon Kokoro conversion for MLX experiments.",
    ),
    "qwen3-tts-06b": ModelSpec(
        key="qwen3-tts-06b",
        repo_id="Qwen/Qwen3-TTS-12Hz-0.6B-Base",
        kind="tts",
        size_hint="medium",
        use="Smaller Apache Qwen3 TTS baseline.",
    ),
    "qwen3-tts-17b-mlx": ModelSpec(
        key="qwen3-tts-17b-mlx",
        repo_id="mlx-community/Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16",
        kind="tts",
        size_hint="large",
        use="Recommended higher-quality Apple Silicon TTS target.",
    ),
    "qwen3-tts-17b": ModelSpec(
        key="qwen3-tts-17b",
        repo_id="Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice",
        kind="tts",
        size_hint="large",
        use="Official Qwen3 TTS custom voice weights.",
    ),
    "higgs-v3-tts-4b": ModelSpec(
        key="higgs-v3-tts-4b",
        repo_id="bosonai/higgs-audio-v3-tts-4b",
        kind="tts",
        size_hint="very large",
        use="Expressive research/non-commercial TTS via SGLang-style serving.",
    ),
    "qwen35-4b-mlx": ModelSpec(
        key="qwen35-4b-mlx",
        repo_id="mlx-community/Qwen3.5-4B-MLX-4bit",
        kind="llm",
        size_hint="medium",
        use="Recommended local LLM for text cleanup/prosody markup.",
    ),
    "qwen3-4b-mlx": ModelSpec(
        key="qwen3-4b-mlx",
        repo_id="mlx-community/Qwen3-4B-4bit",
        kind="llm",
        size_hint="medium",
        use="Stable fallback 4B local LLM for MLX.",
    ),
    "qwen3-4b": ModelSpec(
        key="qwen3-4b",
        repo_id="Qwen/Qwen3-4B",
        kind="llm",
        size_hint="medium",
        use="Official base model if you want to choose your own quant/runtime.",
    ),
    "qwen36-27b-mlx-8bit": ModelSpec(
        key="qwen36-27b-mlx-8bit",
        repo_id="lmstudio-community/Qwen3.6-27B-MLX-8bit",
        kind="llm",
        size_hint="huge",
        use="Large Apple Silicon MLX LLM for high-quality chapter preprocessing experiments.",
    ),
}


DEFAULT_DOWNLOADS = [
    "kokoro",
    "kokoro-mlx",
    "qwen3-tts-06b",
    "qwen3-tts-17b-mlx",
    "qwen35-4b-mlx",
    "qwen3-4b-mlx",
]


def select_models(names: list[str]) -> list[ModelSpec]:
    if not names or names == ["default"]:
        names = DEFAULT_DOWNLOADS
    if names == ["all"]:
        names = list(MODELS)
    specs = []
    for name in names:
        try:
            specs.append(MODELS[name])
        except KeyError as exc:
            known = ", ".join(sorted(MODELS))
            raise ValueError(f"Unknown model {name!r}. Known models: {known}") from exc
    return specs
