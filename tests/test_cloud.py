"""Network-free tests for the DashScope cloud backend.

These exercise pure logic: config parsing/precedence, request-body construction, voice
aliasing, the WAV header canonicalization, and the local clone registry. No HTTP is made.
A single optional live smoke test is guarded behind RUN_CLOUD_TESTS=1.
"""

from __future__ import annotations

import io
import json
import os
import struct
import wave
from pathlib import Path

import pytest

from readalong.cloud_config import CloudConfig, load_cloud_config
from readalong.cloud_tts import (
    DEFAULT_VOICE,
    CloudTtsClient,
    VoiceEnrollmentClient,
    _canonicalize_wav,
    _extract_audio_url,
    _extract_inline_audio,
    _raise_if_error,
)
from readalong.cloud_voices import load_voice_map, remove_voice, save_voice
from readalong.llm import LlmConfig, _auth_headers


# --- config loader ----------------------------------------------------------------


def _write_env(tmp_path: Path, body: str) -> Path:
    p = tmp_path / "dashscope.env"
    p.write_text(body, encoding="utf-8")
    return p


def test_config_parses_env_file(tmp_path: Path) -> None:
    env = _write_env(
        tmp_path,
        "# a comment\n"
        "DASHSCOPE_API_KEY=sk-ws-TESTKEY\n"
        "DASHSCOPE_API_HOST=example.host\n"
        "DASHSCOPE_OPENAI_BASE=https://example.host/compatible-mode/v1\n"
        "DASHSCOPE_BASE=https://example.host/api/v1\n"
        "DASHSCOPE_WORKSPACE_ID=ws-abc\n",
    )
    cfg = load_cloud_config(env)
    assert cfg.api_key == "sk-ws-TESTKEY"
    assert cfg.host == "example.host"
    assert cfg.workspace_id == "ws-abc"
    assert cfg.tts_url() == "https://example.host/api/v1/services/aigc/multimodal-generation/generation"
    assert cfg.chat_url() == "https://example.host/compatible-mode/v1/chat/completions"
    assert cfg.enrollment_url() == "https://example.host/api/v1/services/audio/tts/customization"


def test_config_strips_quotes_and_blank_lines(tmp_path: Path) -> None:
    env = _write_env(tmp_path, '\nDASHSCOPE_API_KEY="sk-quoted"\n\n  \nnot-a-kv-line\n')
    cfg = load_cloud_config(env)
    assert cfg.api_key == "sk-quoted"


def test_env_var_overrides_file(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    env = _write_env(tmp_path, "DASHSCOPE_API_KEY=from-file\nDASHSCOPE_API_HOST=h\n")
    monkeypatch.setenv("DASHSCOPE_API_KEY", "from-env")
    cfg = load_cloud_config(env)
    assert cfg.api_key == "from-env"  # env wins over file


def test_config_derives_bases_from_host(tmp_path: Path) -> None:
    # Only key + host supplied; the two API bases are derived.
    env = _write_env(tmp_path, "DASHSCOPE_API_KEY=k\nDASHSCOPE_API_HOST=h.example\n")
    cfg = load_cloud_config(env)
    assert cfg.dashscope_base == "https://h.example/api/v1"
    assert cfg.openai_base == "https://h.example/compatible-mode/v1"


def test_config_missing_key_raises(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DASHSCOPE_API_KEY", raising=False)
    env = _write_env(tmp_path, "DASHSCOPE_API_HOST=h\n")
    with pytest.raises(RuntimeError, match="No DashScope API key"):
        load_cloud_config(env)


def test_auth_headers_never_leak_key_shape() -> None:
    cfg = CloudConfig(api_key="sk-secret", host="h", openai_base="o",
                      dashscope_base="d", workspace_id="ws")
    headers = cfg.auth_headers(sse=True)
    assert headers["Authorization"] == "Bearer sk-secret"
    assert headers["Content-Type"] == "application/json"
    assert headers["X-DashScope-WorkSpace"] == "ws"
    assert headers["X-DashScope-SSE"] == "enable"
    # workspace header omitted when not configured
    cfg2 = CloudConfig(api_key="k", host="", openai_base="", dashscope_base="", workspace_id="")
    assert "X-DashScope-WorkSpace" not in cfg2.auth_headers()


# --- TTS request building + voice aliasing ----------------------------------------


def _client() -> CloudTtsClient:
    cfg = CloudConfig(api_key="k", host="h", openai_base="o", dashscope_base="d", workspace_id="")
    return CloudTtsClient(config=cfg)


def test_build_payload_shape_and_voice_alias() -> None:
    body = _client().build_payload("Hello world.", voice="narrator")
    assert body["model"] == "qwen3-tts-flash"
    assert body["input"]["text"] == "Hello world."
    assert body["input"]["voice"] == "Ethan"          # narrator -> Ethan alias
    assert body["input"]["language_type"] == "English"
    assert "instructions" not in body["input"]


def test_build_payload_passthrough_unknown_voice() -> None:
    body = _client().build_payload("Hi.", voice="Chelsie")
    assert body["input"]["voice"] == "Chelsie"        # unknown alias -> used verbatim


def test_build_payload_default_voice_when_empty() -> None:
    body = _client().build_payload("Hi.", voice=None)
    assert body["input"]["voice"] == DEFAULT_VOICE


def test_build_payload_includes_instruct() -> None:
    body = _client().build_payload("Hi.", voice="narrator", instruct="calm, slow")
    assert body["input"]["instructions"] == "calm, slow"
    # Optimizer OFF: the directive is used verbatim (not rewritten/expanded by DashScope).
    assert body["input"]["optimize_instructions"] is False


def test_build_payload_model_override() -> None:
    body = _client().build_payload("Hi.", model="qwen3-tts-vc-2026-01-22")
    assert body["model"] == "qwen3-tts-vc-2026-01-22"


def test_build_payload_rejects_empty_text() -> None:
    with pytest.raises(ValueError, match="non-empty"):
        _client().build_payload("   ")


# --- response extraction + WAV canonicalization -----------------------------------


def test_extract_audio_url() -> None:
    data = {"output": {"audio": {"url": "https://oss/x.wav"}}}
    assert _extract_audio_url(data) == "https://oss/x.wav"
    assert _extract_audio_url({"output": {}}) is None
    assert _extract_audio_url({}) is None


def test_extract_inline_audio_handles_data_uri() -> None:
    import base64

    pcm = b"\x01\x02\x03\x04"
    b64 = base64.b64encode(pcm).decode()
    assert _extract_inline_audio({"output": {"audio": {"data": b64}}}) == pcm
    assert _extract_inline_audio(
        {"output": {"audio": {"data": f"data:audio/pcm;base64,{b64}"}}}
    ) == pcm


def _bogus_header_wav() -> bytes:
    """A 0.1s WAV but with DashScope-style sentinel (~2GB) RIFF/data chunk sizes."""
    sr, n = 24000, 2400
    pcm = struct.pack("<%dh" % n, *([0] * n))
    # Build the WAV manually with bogus sizes so the stdlib wave module mis-reads it.
    riff = b"RIFF" + struct.pack("<I", 0x7FFFFFFF) + b"WAVE"
    fmt = b"fmt " + struct.pack("<IHHIIHH", 16, 1, 1, sr, sr * 2, 2, 16)
    data = b"data" + struct.pack("<I", 0x7FFFFFFF) + pcm
    return riff + fmt + data


def test_raise_if_error_surfaces_logical_error() -> None:
    # A 200 body with a logical error code must raise the real message...
    with pytest.raises(RuntimeError, match="DashScope error DataInspectionFailed: blocked"):
        _raise_if_error({"code": "DataInspectionFailed", "message": "blocked"})
    # ...while a clean response (no code, or an empty-string code) is a no-op.
    _raise_if_error({"output": {"audio": {"url": "https://oss/x.wav"}}})
    _raise_if_error({"code": "", "output": {}})


def test_synthesize_surfaces_dashscope_error_code() -> None:
    """A 200 response carrying a DashScope error code raises that message, not the generic
    'no audio url' fallback (which would mask the real cause). Network-free: a fake session
    returns the error body so no HTTP is made."""

    class _Resp:
        status_code = 200

        def json(self):
            return {"code": "Throttling.RateQuota", "message": "quota exceeded"}

    class _Session:
        def post(self, *a, **k):
            return _Resp()

    client = _client()
    client._session = _Session()
    with pytest.raises(RuntimeError, match="Throttling.RateQuota: quota exceeded"):
        client.synthesize("Hello.", voice="narrator")


def test_canonicalize_wav_fixes_bogus_header() -> None:
    raw = _bogus_header_wav()
    # The stdlib wave module trusts the bogus header -> absurd frame count.
    with wave.open(io.BytesIO(raw), "rb") as w:
        assert w.getnframes() > 1_000_000_000
    fixed = _canonicalize_wav(raw)
    with wave.open(io.BytesIO(fixed), "rb") as w:
        assert w.getnframes() == 2400            # honest count now
        assert abs(w.getnframes() / w.getframerate() - 0.1) < 1e-6
        assert w.getsampwidth() == 2 and w.getnchannels() == 1


# --- voice enrollment payload ------------------------------------------------------


def test_enroll_payload_uses_base64_data_uri() -> None:
    cfg = CloudConfig(api_key="k", host="h", openai_base="o", dashscope_base="d", workspace_id="")
    enroller = VoiceEnrollmentClient(config=cfg)
    body = enroller.build_enroll_payload("data:audio/wav;base64,QUJD", "grant")
    assert body["model"] == "qwen-voice-enrollment"
    assert body["input"]["action"] == "create"
    assert body["input"]["target_model"] == enroller.target_model
    assert body["input"]["preferred_name"] == "grant"
    assert body["input"]["audio"]["data"] == "data:audio/wav;base64,QUJD"


# --- local clone registry ----------------------------------------------------------


def test_voice_store_roundtrip(tmp_path: Path) -> None:
    store = tmp_path / "voices.json"
    assert load_voice_map(store) == {}                # missing file -> empty
    save_voice("grant", "vc-grant-1", "qwen3-tts-vc-x", source="ref.wav", path=store)
    voices = load_voice_map(store)
    assert voices["grant"]["voice_id"] == "vc-grant-1"
    assert voices["grant"]["model"] == "qwen3-tts-vc-x"
    # re-enroll overwrites
    save_voice("grant", "vc-grant-2", "qwen3-tts-vc-x", path=store)
    assert load_voice_map(store)["grant"]["voice_id"] == "vc-grant-2"
    # delete
    assert remove_voice("grant", store) is True
    assert load_voice_map(store) == {}
    assert remove_voice("grant", store) is False


def test_voice_store_tolerates_corrupt_file(tmp_path: Path) -> None:
    store = tmp_path / "voices.json"
    store.write_text("{ this is not json", encoding="utf-8")
    assert load_voice_map(store) == {}                # corrupt cache must not crash


# --- LLM auth header path ----------------------------------------------------------


def test_llm_auth_header_only_when_key_set() -> None:
    assert _auth_headers(LlmConfig()) is None                       # local: no auth
    assert _auth_headers(LlmConfig(api_key="sk-x")) == {"Authorization": "Bearer sk-x"}


# --- cloud TTS server request validation (import the script as a module) ----------


def _load_server_module():
    """Import scripts/cloud_tts_server.py so we can unit-test its request handling.

    The script lives outside the package; load it by path. It only needs the package on
    sys.path (the conftest/pyproject already arranges that for tests).
    """
    import importlib.util

    path = Path(__file__).resolve().parent.parent / "scripts" / "cloud_tts_server.py"
    spec = importlib.util.spec_from_file_location("cloud_tts_server", path)
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(mod)
    return mod


def test_server_resolves_clone_voice_first() -> None:
    mod = _load_server_module()
    mod._CLONE_VOICES = {"grant": {"voice_id": "vc-grant-9", "model": "qwen3-tts-vc-x"}}
    # A name present in the clone registry resolves to its id + VC model.
    assert mod._resolve_request_voice("grant") == ("vc-grant-9", "qwen3-tts-vc-x")
    # An unknown name passes through with no model override (alias handled downstream).
    assert mod._resolve_request_voice("Cherry") == ("Cherry", None)
    # Empty -> default voice.
    vid, model = mod._resolve_request_voice(None)
    assert model is None and vid


# --- optional live smoke test (guarded) -------------------------------------------


@pytest.mark.skipif(os.environ.get("RUN_CLOUD_TESTS") != "1",
                    reason="set RUN_CLOUD_TESTS=1 to run the live DashScope smoke test (costs a few chars)")
def test_live_tts_smoke() -> None:
    cfg = load_cloud_config()
    audio = CloudTtsClient(config=cfg).synthesize("Hello from Readalong.", voice="narrator")
    with wave.open(io.BytesIO(audio), "rb") as w:
        assert 0.2 < w.getnframes() / w.getframerate() < 10.0
        assert w.getframerate() == 24000
