from __future__ import annotations

import tempfile
import wave
import shlex
import subprocess
from abc import ABC, abstractmethod
from pathlib import Path


class TtsBackend(ABC):
    @abstractmethod
    def synthesize(self, text: str, output_wav: Path, voice: str, speed: float) -> None:
        raise NotImplementedError


def _ensure_wav_bytes(data: bytes, source: str) -> bytes:
    """Sanity-check that ``data`` looks like a RIFF/WAVE payload before we write it to disk.

    A local/proxy TTS server can return HTTP 200 with a JSON error body (or an HTML error
    page) instead of audio. Writing that verbatim to a ``.wav`` produces a file that fails
    to play and is confusing to debug. The WAV magic is the 4-byte ``RIFF`` tag followed by
    a 4-byte size and the ``WAVE`` form type, so we check both the ``RIFF`` and ``WAVE``
    markers. On mismatch we raise with a short, key-free snippet of what came back instead.
    """
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WAVE":
        return data
    snippet = data[:200].decode("utf-8", "replace").strip()
    raise RuntimeError(
        f"{source} did not return WAV audio (got {len(data)} bytes, not RIFF/WAVE). "
        f"Response starts with: {snippet!r}"
    )


class KokoroBackend(TtsBackend):
    def __init__(self, lang_code: str = "a") -> None:
        try:
            from kokoro import KPipeline
        except ImportError as exc:
            raise RuntimeError(
                "Kokoro backend requires: python -m pip install -e '.[kokoro]'"
            ) from exc
        self.pipeline = KPipeline(lang_code=lang_code)

    def synthesize(self, text: str, output_wav: Path, voice: str, speed: float) -> None:
        try:
            import numpy as np
            import soundfile as sf
        except ImportError as exc:
            raise RuntimeError("Kokoro backend requires numpy and soundfile") from exc

        output_wav.parent.mkdir(parents=True, exist_ok=True)
        generator = self.pipeline(text, voice=voice, speed=speed)
        chunks = []
        sample_rate = 24000
        for _, _, audio in generator:
            chunks.append(np.asarray(audio, dtype=np.float32))
        if not chunks:
            raise RuntimeError("Kokoro produced no audio")
        sf.write(str(output_wav), np.concatenate(chunks), sample_rate)


class OpenAiSpeechBackend(TtsBackend):
    def __init__(
        self,
        url: str = "http://127.0.0.1:8000/v1/audio/speech",
        model: str = "local-tts",
        timeout: int = 600,
    ) -> None:
        self.url = url
        self.model = model
        self.timeout = timeout

    def synthesize(self, text: str, output_wav: Path, voice: str, speed: float) -> None:
        try:
            import requests
        except ImportError as exc:
            raise RuntimeError("OpenAI-compatible speech backend requires requests") from exc

        payload = {
            "model": self.model,
            "input": text,
            "voice": voice,
            "response_format": "wav",
            "speed": speed,
        }
        response = requests.post(self.url, json=payload, timeout=self.timeout)
        response.raise_for_status()
        audio = _ensure_wav_bytes(response.content, f"speech server {self.url}")
        output_wav.parent.mkdir(parents=True, exist_ok=True)
        output_wav.write_bytes(audio)


class CommandBackend(TtsBackend):
    def __init__(
        self,
        template: str,
        model_path: str = "",
        tokens_per_second: float = 8.34,
        chars_per_second: float = 13.0,
        token_headroom: float = 1.8,
        min_tokens: int = 64,
        max_audio_seconds: float = 45.0,
    ) -> None:
        if not template:
            raise ValueError("--tts-command is required when --tts-backend command")
        self.template = template
        self.model_path = model_path
        # Used to compute a per-chunk {max_tokens}. Autoregressive TTS that fails to emit an
        # end-of-speech token will otherwise generate dead air up to a fixed cap (Qwen3-TTS at
        # 12Hz hits ~122.88s at max_tokens=1024). Sizing the cap to the chunk bounds runaway.
        self.tokens_per_second = tokens_per_second
        self.chars_per_second = chars_per_second
        self.token_headroom = token_headroom
        self.min_tokens = min_tokens
        self.max_audio_seconds = max_audio_seconds

    def estimate_max_tokens(self, text: str) -> int:
        est_seconds = max(1.0, len(text) / max(self.chars_per_second, 1.0))
        tokens = int(est_seconds * self.tokens_per_second * self.token_headroom)
        ceiling = int(self.max_audio_seconds * self.tokens_per_second)
        return max(self.min_tokens, min(tokens, ceiling))

    def synthesize(self, text: str, output_wav: Path, voice: str, speed: float) -> None:
        output_wav.parent.mkdir(parents=True, exist_ok=True)
        # Clear any output from a previous call before running. Some CLIs write sharded
        # {stem}_NNN.wav files that we collate afterwards; if a stale output_wav already
        # exists (e.g. a retried near-silent render) the "if not output_wav.exists()"
        # collation below is skipped, which would orphan the new shards and keep the old
        # audio. Removing both up front makes every call—including retries—self-contained.
        output_wav.unlink(missing_ok=True)
        for shard in output_wav.parent.glob(f"{output_wav.stem}_*.wav"):
            shard.unlink(missing_ok=True)
        with tempfile.NamedTemporaryFile("w", suffix=".txt", encoding="utf-8", delete=False) as handle:
            handle.write(text)
            input_path = Path(handle.name)
        try:
            command = self.template.format(
                input=shlex.quote(str(input_path)),
                output=shlex.quote(str(output_wav)),
                output_dir=shlex.quote(str(output_wav.parent)),
                output_stem=shlex.quote(output_wav.stem),
                voice=shlex.quote(voice),
                speed=speed,
                model=shlex.quote(self.model_path),
                max_tokens=self.estimate_max_tokens(text),
            )
            subprocess.run(command, shell=True, check=True)
            if not output_wav.exists():
                matches = sorted(output_wav.parent.glob(f"{output_wav.stem}_*.wav"))
                if len(matches) == 1:
                    matches[0].replace(output_wav)
                elif len(matches) > 1:
                    _concat_wavs(matches, output_wav)
                    for match in matches:
                        match.unlink(missing_ok=True)
        finally:
            input_path.unlink(missing_ok=True)


class MlxServerBackend(TtsBackend):
    """Talks to the persistent single-threaded MLX TTS server (scripts/tts_server.py),
    which keeps the model resident. `control` decides whether the per-call voice string
    is sent as a VoiceDesign `instruct` directive or a fixed named `voice`."""

    def __init__(self, url: str, control: str = "instruct", max_tokens: int = 1200,
                 timeout: int = 600) -> None:
        self.url = url
        self.control = control
        self.max_tokens = max_tokens
        self.timeout = timeout

    def synthesize(self, text: str, output_wav: Path, voice: str, speed: float) -> None:
        try:
            import requests
        except ImportError as exc:
            raise RuntimeError("MlxServerBackend requires requests") from exc

        payload = {"input": text, "response_format": "wav", "speed": speed,
                   "max_tokens": self.max_tokens}
        if self.control == "voice":
            payload["voice"] = voice
        else:
            payload["instruct"] = voice
        try:
            response = requests.post(self.url, json=payload, timeout=self.timeout)
        except requests.exceptions.ConnectionError as exc:
            raise RuntimeError(
                f"TTS server not reachable at {self.url}. Start it with: "
                "python scripts/tts_server.py --model <path> --port 8123"
            ) from exc
        if response.status_code != 200:
            raise RuntimeError(f"TTS server error {response.status_code}: {response.text[:300]}")
        audio = _ensure_wav_bytes(response.content, f"TTS server {self.url}")
        output_wav.parent.mkdir(parents=True, exist_ok=True)
        output_wav.write_bytes(audio)


class SineDebugBackend(TtsBackend):
    def synthesize(self, text: str, output_wav: Path, voice: str, speed: float) -> None:
        import math
        import struct

        output_wav.parent.mkdir(parents=True, exist_ok=True)
        sample_rate = 24000
        duration = max(0.4, min(3.0, len(text) / 180.0 / max(speed, 0.1)))
        samples = int(sample_rate * duration)
        freq = 220 + (abs(hash(voice)) % 220)
        with wave.open(str(output_wav), "wb") as wav:
            wav.setnchannels(1)
            wav.setsampwidth(2)
            wav.setframerate(sample_rate)
            frames = bytearray()
            for i in range(samples):
                value = int(32767 * 0.08 * math.sin(2 * math.pi * freq * i / sample_rate))
                frames.extend(struct.pack("<h", value))
            wav.writeframes(bytes(frames))


def make_backend(
    name: str,
    speech_url: str,
    speech_model: str,
    lang_code: str,
    command: str = "",
    model_path: str = "",
    max_audio_seconds: float = 45.0,
) -> TtsBackend:
    if name == "kokoro":
        return KokoroBackend(lang_code=lang_code)
    if name == "openai-speech":
        return OpenAiSpeechBackend(url=speech_url, model=speech_model)
    if name == "command":
        return CommandBackend(template=command, model_path=model_path, max_audio_seconds=max_audio_seconds)
    if name == "debug":
        return SineDebugBackend()
    raise ValueError(f"Unsupported TTS backend: {name}")


def _concat_wavs(inputs: list[Path], output: Path) -> None:
    with wave.open(str(inputs[0]), "rb") as first:
        params = first.getparams()
    with wave.open(str(output), "wb") as out:
        out.setparams(params)
        for path in inputs:
            with wave.open(str(path), "rb") as wav:
                if wav.getparams()[:3] != params[:3]:
                    raise RuntimeError(f"WAV format mismatch from command backend: {path}")
                out.writeframes(wav.readframes(wav.getnframes()))


def validate_wav(path: Path) -> None:
    with wave.open(str(path), "rb") as wav:
        if wav.getnframes() == 0:
            raise RuntimeError(f"Empty WAV file: {path}")
