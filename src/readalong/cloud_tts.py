"""DashScope (Alibaba Cloud Model Studio) text-to-speech + voice cloning client.

This is the cloud counterpart to the local MLX TTS in :mod:`readalong.tts`. It calls
the *native* DashScope REST API directly with ``requests`` (no ``dashscope`` SDK, no
ffmpeg) and returns 16-bit mono WAV bytes — the same currency the rest of the pipeline
(``audio.py``, ``package.py``) already speaks.

Why the native API and not the OpenAI-compatible ``/audio/speech``: as of this account
DashScope exposes TTS only through ``services/aigc/multimodal-generation/generation``
(verified empirically — see ``scripts/cloud_verify.py``). That endpoint, in
non-streaming mode, returns a *URL* to a generated WAV rather than the bytes inline, so
we do a second GET to fetch the audio. We keep calls cheap: one synthesis = one
generation request + one download.

Cost note: DashScope bills TTS per input *character*. Keep chunks paragraph-sized (the
LLM judge already does this) and avoid re-synthesizing.
"""

from __future__ import annotations

import base64
import io
import time
from dataclasses import dataclass, field

from .cloud_config import CloudConfig

# Default synthesis model. ``qwen3-tts-flash`` is the stable, low-latency flagship that
# accepts a named ``voice`` and returns 24kHz/16-bit/mono PCM. Voice-clone synthesis uses
# a ``qwen3-tts-vc-*`` model instead (passed explicitly by the caller).
DEFAULT_TTS_MODEL = "qwen3-tts-flash"

# Friendly, audiobook-oriented aliases → real DashScope voice ids. The pipeline and the
# tvOS app speak in terms of a small, stable set of narrator names; this indirection lets
# us remap to different underlying voices later without changing callers. Unknown names
# pass through unchanged so any of DashScope's 40+ voices can still be used directly.
VOICE_ALIASES = {
    "narrator": "Ethan",        # warm, even male narrator — the default audiobook voice
    "warm": "Ethan",
    "warm-male": "Ethan",
    "warm-female": "Cherry",
    "bright": "Chelsie",
    "calm": "Serena",
    "deep": "Vincent",
    "storyteller": "Ethan",
}

# Default voice when the caller passes nothing.
DEFAULT_VOICE = "Ethan"

# Retry policy for transient failures (rate limits / server errors). DashScope returns 429
# under throttling and 5xx on transient faults; both are safe to retry with backoff. 4xx
# other than 429 (bad request, auth) are NOT retried — they will not get better.
_RETRY_STATUSES = {429, 500, 502, 503, 504}


@dataclass
class CloudTtsClient:
    """Synthesize speech via DashScope, returning WAV bytes.

    One client is cheap to construct and holds a ``requests.Session`` so repeated calls
    reuse the TLS connection (meaningful when narrating a whole book chunk-by-chunk).
    """

    config: CloudConfig
    model: str = DEFAULT_TTS_MODEL
    language_type: str = "English"
    timeout: float = 120.0
    max_retries: int = 3
    backoff_seconds: float = 1.5
    _session: object = field(default=None, repr=False, compare=False)

    def _requests(self):
        try:
            import requests
        except ImportError as exc:  # pragma: no cover - environment guarantees requests
            raise RuntimeError("CloudTtsClient requires the 'requests' package") from exc
        if self._session is None:
            self._session = requests.Session()
        return requests, self._session

    def resolve_voice(self, voice: str | None) -> str:
        """Map a friendly alias to a real DashScope voice id (pass-through if unknown)."""
        if not voice:
            return DEFAULT_VOICE
        return VOICE_ALIASES.get(voice.strip().lower(), voice)

    def build_payload(
        self,
        text: str,
        voice: str | None = None,
        *,
        model: str | None = None,
        instruct: str | None = None,
    ) -> dict:
        """Build the JSON body for the generation endpoint.

        Kept pure (no I/O) so tests can assert the request shape without the network.
        ``instruct`` is an optional natural-language delivery directive (mood/pacing);
        DashScope's instruct-capable models honor it, others ignore it harmlessly.
        """
        clean = (text or "").strip()
        if not clean:
            raise ValueError("cloud TTS requires non-empty input text")
        inp: dict[str, object] = {
            "text": clean,
            "voice": self.resolve_voice(voice),
            "language_type": self.language_type,
        }
        if instruct:
            # ``optimize_instructions`` is sent as False so DashScope uses the directive's
            # exact words (a tuned voice description) rather than rewriting/expanding it;
            # harmless for models that ignore instructions.
            inp["instructions"] = instruct
            inp["optimize_instructions"] = False
        return {"model": model or self.model, "input": inp}

    def synthesize(
        self,
        text: str,
        voice: str | None = None,
        *,
        model: str | None = None,
        instruct: str | None = None,
    ) -> bytes:
        """Synthesize ``text`` and return canonical 16-bit mono WAV bytes.

        Raises ``RuntimeError`` with a key-free, actionable message on failure. Retries
        429/5xx with exponential backoff up to ``max_retries``.

        The returned WAV is *re-encoded* to a sane header (see :func:`_canonicalize_wav`).
        This is not cosmetic: DashScope streams the result WAV with placeholder ~2GB
        chunk sizes in the RIFF/``data`` headers, which the stdlib ``wave`` module
        (used by ``audio.py``'s ``wav_duration``/``concat_wavs``) trusts verbatim,
        yielding ~12-hour durations and broken concatenation. Canonicalizing fixes the
        header so the rest of the pipeline reads correct timings.
        """
        payload = self.build_payload(text, voice, model=model, instruct=instruct)
        data = self._post_with_retry(self.config.tts_url(), payload)
        # DashScope sometimes reports a logical failure (moderation, quota, bad voice) as an
        # HTTP 200 with a "code"/"message" body and no audio. Surface that real message rather
        # than the generic "no audio url" below, which would otherwise mask the cause.
        _raise_if_error(data)
        audio_url = _extract_audio_url(data)
        if audio_url:
            return _canonicalize_wav(self._download(audio_url))
        # Some models/modes may inline base64 PCM instead of a URL; handle that too.
        inline = _extract_inline_audio(data)
        if inline is not None:
            return _pcm_to_wav(inline)
        raise RuntimeError(
            "DashScope TTS response contained no audio url or data; "
            f"keys seen: {sorted((data.get('output') or {}).keys())}"
        )

    def _post_with_retry(self, url: str, payload: dict) -> dict:
        requests, session = self._requests()
        headers = self.config.auth_headers()
        last_err: Exception | None = None
        for attempt in range(self.max_retries):
            try:
                resp = session.post(url, json=payload, headers=headers, timeout=self.timeout)
            except requests.exceptions.RequestException as exc:
                last_err = exc
                if attempt < self.max_retries - 1:  # don't sleep after the final attempt
                    self._sleep(attempt)
                continue
            if resp.status_code == 200:
                try:
                    return resp.json()
                except ValueError as exc:
                    raise RuntimeError(
                        f"DashScope returned non-JSON 200 response: {resp.text[:200]}"
                    ) from exc
            if resp.status_code in _RETRY_STATUSES and attempt < self.max_retries - 1:
                last_err = RuntimeError(f"HTTP {resp.status_code}: {resp.text[:200]}")
                self._sleep(attempt, retry_after=resp.headers.get("Retry-After"))
                continue
            # Non-retryable (or out of retries): surface the server's message, never the key.
            raise RuntimeError(
                f"DashScope TTS request failed (HTTP {resp.status_code}): {resp.text[:300]}"
            )
        raise RuntimeError(f"DashScope TTS request failed after {self.max_retries} attempts: {last_err}")

    def _download(self, url: str) -> bytes:
        requests, session = self._requests()
        last_err: Exception | None = None
        for attempt in range(self.max_retries):
            try:
                # The result URL is a presigned OSS link; no auth header needed (and we
                # must not leak our bearer token to a third-party storage host).
                resp = session.get(url, timeout=self.timeout)
            except requests.exceptions.RequestException as exc:
                last_err = exc
                if attempt < self.max_retries - 1:  # don't sleep after the final attempt
                    self._sleep(attempt)
                continue
            if resp.status_code == 200:
                return resp.content
            if resp.status_code in _RETRY_STATUSES and attempt < self.max_retries - 1:
                last_err = RuntimeError(f"HTTP {resp.status_code}")
                self._sleep(attempt)
                continue
            raise RuntimeError(f"Failed to download synthesized audio (HTTP {resp.status_code})")
        raise RuntimeError(f"Failed to download synthesized audio after retries: {last_err}")

    def _sleep(self, attempt: int, retry_after: str | None = None) -> None:
        if retry_after:
            try:
                time.sleep(min(float(retry_after), 30.0))
                return
            except (TypeError, ValueError):
                pass
        time.sleep(self.backoff_seconds * (2 ** attempt))


def _raise_if_error(data: dict) -> None:
    """Raise a clean, key-free ``RuntimeError`` if a DashScope 200 body carries an error.

    DashScope can return HTTP 200 with a top-level ``code``/``message`` describing a logical
    failure (content moderation, quota exhaustion, an invalid voice) instead of an error
    status. Both the TTS generation path and the enrollment path must treat that as a failure
    so callers see the actual reason. ``code`` is only meaningful when truthy (a successful
    response either omits it or sets it to an empty string).
    """
    code = data.get("code")
    if code:
        raise RuntimeError(f"DashScope error {code}: {data.get('message')}")


def _extract_audio_url(data: dict) -> str | None:
    """Pull ``output.audio.url`` from a generation response, tolerant of shape drift."""
    output = data.get("output") or {}
    audio = output.get("audio") or {}
    if isinstance(audio, dict):
        url = audio.get("url")
        if isinstance(url, str) and url:
            return url
    return None


def _extract_inline_audio(data: dict) -> bytes | None:
    """Pull inline base64 PCM (``output.audio.data``) if a URL wasn't provided."""
    output = data.get("output") or {}
    audio = output.get("audio") or {}
    if isinstance(audio, dict):
        b64 = audio.get("data")
        if isinstance(b64, str) and b64:
            # Tolerate a ``data:...;base64,`` prefix.
            if "," in b64 and b64.strip().startswith("data:"):
                b64 = b64.split(",", 1)[1]
            try:
                return base64.b64decode(b64)
            except (ValueError, base64.binascii.Error):  # type: ignore[attr-defined]
                return None
    return None


def _canonicalize_wav(raw: bytes) -> bytes:
    """Re-encode arbitrary WAV bytes into a canonical 16-bit PCM WAV with a correct header.

    DashScope's non-streaming result URL is a *streamed* WAV: its RIFF and ``data`` chunk
    sizes are sentinel values (~0x7FFFFFFF) rather than the real byte counts, because the
    server starts writing before it knows the final length. ``soundfile`` decodes the
    actual sample data correctly (it scans), but the stdlib ``wave`` module — which the
    rest of this codebase uses for duration and concatenation — trusts the header and
    reports a ~12-hour clip. We decode with soundfile and re-write a well-formed WAV so
    every clip the pipeline sees has an honest header.

    Falls back to returning the bytes unchanged if soundfile isn't importable (the caller
    then gets whatever DashScope sent — better than crashing).
    """
    try:
        import io as _io

        import numpy as np  # noqa: F401  (soundfile pulls numpy; import documents the dep)
        import soundfile as sf
    except ImportError:  # pragma: no cover - soundfile is a declared dependency
        return raw

    try:
        data, sample_rate = sf.read(_io.BytesIO(raw), dtype="int16")
    except Exception as exc:
        # The presigned download didn't return decodable WAV/audio bytes — most often an
        # HTML/XML error page or a truncated body from the OSS host. Surface a clean,
        # actionable error instead of letting a raw libsndfile "Format not recognised"
        # escape (and never return the broken bytes downstream, where the header math would
        # mislead audio.py into ~12-hour durations).
        raise RuntimeError(
            f"DashScope returned audio that could not be decoded as WAV "
            f"({len(raw)} bytes; first bytes: {raw[:16]!r}): {exc}"
        ) from exc
    out = _io.BytesIO()
    sf.write(out, data, sample_rate, subtype="PCM_16", format="WAV")
    return out.getvalue()


def _pcm_to_wav(pcm: bytes, sample_rate: int = 24000, sample_width: int = 2, channels: int = 1) -> bytes:
    """Wrap raw little-endian PCM (DashScope's streaming format) in a WAV container.

    DashScope's inline/streaming audio is headerless 24kHz/16-bit/mono PCM. The
    non-streaming URL path already returns a full WAV, so this only runs for the inline
    fallback. Uses the stdlib ``wave`` module to avoid a soundfile dependency here.
    """
    import wave

    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        wav.setnchannels(channels)
        wav.setsampwidth(sample_width)
        wav.setframerate(sample_rate)
        wav.writeframes(pcm)
    return buf.getvalue()


# --- Voice cloning / enrollment ----------------------------------------------------


# Qwen-TTS voice-clone synthesis runs on a ``qwen3-tts-vc-*`` model. Enrollment is done
# through the ``qwen-voice-enrollment`` meta-model with this as the ``target_model``, so
# the produced voice id is usable by the same generation endpoint as named voices.
DEFAULT_VC_TARGET_MODEL = "qwen3-tts-vc-2026-01-22"


@dataclass
class VoiceEnrollmentClient:
    """Enroll a reference WAV as a cloned voice via DashScope voice customization.

    Uses the Qwen-TTS enrollment flavor, which accepts the reference audio **inline as
    base64** (a data URI). That is deliberately chosen over the CosyVoice flavor — which
    requires a *publicly accessible* audio URL — so a user can clone a purely local WAV
    with no object storage or public hosting.
    """

    config: CloudConfig
    target_model: str = DEFAULT_VC_TARGET_MODEL
    timeout: float = 120.0
    max_retries: int = 3
    backoff_seconds: float = 1.5

    def build_enroll_payload(self, audio_b64_data_uri: str, preferred_name: str) -> dict:
        """Build the create-voice request body (pure, for testing the request shape)."""
        return {
            "model": "qwen-voice-enrollment",
            "input": {
                "action": "create",
                "target_model": self.target_model,
                "preferred_name": preferred_name,
                "audio": {"data": audio_b64_data_uri},
            },
        }

    def enroll(self, wav_bytes: bytes, preferred_name: str, *, mime: str = "audio/wav") -> str:
        """Enroll ``wav_bytes`` and return the new voice id (``output.voice``).

        ``preferred_name`` is a short prefix DashScope incorporates into the voice id.
        Reference audio should be ~10–20s of clean speech (max 60s, <10MB, ≥24kHz).
        """
        data_uri = f"data:{mime};base64,{base64.b64encode(wav_bytes).decode('ascii')}"
        payload = self.build_enroll_payload(data_uri, preferred_name)
        data = _post_json(self.config.enrollment_url(), payload, self.config,
                          self.timeout, self.max_retries, self.backoff_seconds)
        voice_id = (data.get("output") or {}).get("voice")
        if not voice_id:
            raise RuntimeError(
                f"Voice enrollment returned no voice id. Response output: "
                f"{(data.get('output') or {})!r}"
            )
        return voice_id

    def list_voices(self, prefix: str | None = None) -> list[dict]:
        """List enrolled voices (optionally filtered by prefix)."""
        inp: dict[str, object] = {"action": "list"}
        if prefix:
            inp["prefix"] = prefix
        payload = {"model": "qwen-voice-enrollment", "input": inp}
        data = _post_json(self.config.enrollment_url(), payload, self.config,
                          self.timeout, self.max_retries, self.backoff_seconds)
        out = data.get("output") or {}
        voices = out.get("voice_list") or out.get("voices") or []
        return voices if isinstance(voices, list) else []

    def delete_voice(self, voice_id: str) -> None:
        """Delete an enrolled voice by id (housekeeping; cloned voices may incur storage)."""
        payload = {
            "model": "qwen-voice-enrollment",
            "input": {"action": "delete", "voice": voice_id},
        }
        _post_json(self.config.enrollment_url(), payload, self.config,
                   self.timeout, self.max_retries, self.backoff_seconds)


def _post_json(url: str, payload: dict, config: CloudConfig, timeout: float,
               max_retries: int, backoff: float) -> dict:
    """POST JSON to a DashScope endpoint with retry/backoff; return parsed JSON.

    Shared by the enrollment client. Mirrors the retry policy of ``CloudTtsClient`` but
    is a free function so enrollment doesn't need a persistent session.
    """
    try:
        import requests
    except ImportError as exc:  # pragma: no cover
        raise RuntimeError("DashScope cloud calls require the 'requests' package") from exc
    headers = config.auth_headers()
    last_err: Exception | None = None
    for attempt in range(max_retries):
        try:
            resp = requests.post(url, json=payload, headers=headers, timeout=timeout)
        except requests.exceptions.RequestException as exc:
            last_err = exc
            if attempt < max_retries - 1:  # don't sleep after the final attempt
                time.sleep(backoff * (2 ** attempt))
            continue
        if resp.status_code == 200:
            try:
                data = resp.json()
            except ValueError as exc:
                raise RuntimeError(f"DashScope returned non-JSON 200: {resp.text[:200]}") from exc
            # DashScope reports logical errors with a 200 + a "code" field sometimes; surface it.
            _raise_if_error(data)
            return data
        if resp.status_code in _RETRY_STATUSES and attempt < max_retries - 1:
            last_err = RuntimeError(f"HTTP {resp.status_code}: {resp.text[:200]}")
            time.sleep(backoff * (2 ** attempt))
            continue
        raise RuntimeError(f"DashScope request failed (HTTP {resp.status_code}): {resp.text[:300]}")
    raise RuntimeError(f"DashScope request failed after {max_retries} attempts: {last_err}")
