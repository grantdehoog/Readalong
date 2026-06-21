import io
import sys
import types
import wave
from pathlib import Path

import pytest

from readalong.tts import (
    CommandBackend,
    MlxServerBackend,
    OpenAiSpeechBackend,
    _ensure_wav_bytes,
)

SR = 24000


def _wav_bytes(seconds: float = 0.1) -> bytes:
    buf = io.BytesIO()
    w = wave.open(buf, "wb")
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(SR)
    w.writeframes(b"\x00\x00" * int(SR * seconds))
    w.close()
    return buf.getvalue()

# A tiny TTS stand-in: writes two sharded {prefix}_NNN.wav files into {output_dir}, like
# mlx_audio. Each shard is 0.3s of silence. Driven via the command template below.
_FAKE_TOOL = (
    "import sys, wave, os\n"
    "outdir, prefix = sys.argv[1], sys.argv[2]\n"
    "for idx in range(2):\n"
    "    p = os.path.join(outdir, f'{prefix}_{idx:03d}.wav')\n"
    "    w = wave.open(p, 'wb'); w.setnchannels(1); w.setsampwidth(2); w.setframerate(%d)\n"
    "    w.writeframes(b'\\x00\\x00' * int(%d * 0.3)); w.close()\n"
) % (SR, SR)


def _template(tool_path: Path) -> str:
    py = sys.executable
    return f'{py} {tool_path} {{output_dir}} {{output_stem}}'


def test_command_backend_collates_shards(tmp_path: Path) -> None:
    tool = tmp_path / "fake_tool.py"
    tool.write_text(_FAKE_TOOL, encoding="utf-8")
    backend = CommandBackend(template=_template(tool))
    out = tmp_path / "audio" / "0001-seg.wav"

    backend.synthesize("hello there", out, voice="x", speed=1.0)

    assert out.exists()
    with wave.open(str(out), "rb") as w:
        # two 0.3s shards collated into ~0.6s
        assert abs(w.getnframes() / w.getframerate() - 0.6) < 0.05
    # no orphan shards left behind
    assert sorted(p.name for p in out.parent.glob("*.wav")) == ["0001-seg.wav"]


def test_command_backend_second_call_leaves_no_orphans(tmp_path: Path) -> None:
    """A retried render (same output path) must not orphan the previous call's shards."""
    tool = tmp_path / "fake_tool.py"
    tool.write_text(_FAKE_TOOL, encoding="utf-8")
    backend = CommandBackend(template=_template(tool))
    out = tmp_path / "audio" / "0001-seg.wav"

    backend.synthesize("hello there", out, voice="x", speed=1.0)
    backend.synthesize("hello there", out, voice="x", speed=1.0)  # retry

    assert out.exists()
    assert sorted(p.name for p in out.parent.glob("*.wav")) == ["0001-seg.wav"]


def test_estimate_max_tokens_is_bounded() -> None:
    backend = CommandBackend(template="echo", max_audio_seconds=45.0)
    assert backend.estimate_max_tokens("") >= backend.min_tokens
    ceiling = int(backend.max_audio_seconds * backend.tokens_per_second)
    assert backend.estimate_max_tokens("x" * 100000) == ceiling


# --- WAV sanity-check guard (pass-1 suspected item #1) -----------------------


def test_ensure_wav_bytes_accepts_real_wav() -> None:
    data = _wav_bytes()
    assert _ensure_wav_bytes(data, "x") is data  # passes through unchanged


def test_ensure_wav_bytes_rejects_json_error_body() -> None:
    with pytest.raises(RuntimeError) as exc:
        _ensure_wav_bytes(b'{"error": "quota exceeded"}', "speech server http://h")
    msg = str(exc.value)
    assert "did not return WAV" in msg
    assert "quota exceeded" in msg  # surfaces a snippet of what actually came back


def test_ensure_wav_bytes_rejects_empty_and_truncated() -> None:
    with pytest.raises(RuntimeError):
        _ensure_wav_bytes(b"", "x")
    with pytest.raises(RuntimeError):
        _ensure_wav_bytes(b"RIFF\x00\x00", "x")  # too short, no WAVE form type
    with pytest.raises(RuntimeError):
        _ensure_wav_bytes(b"RIFF1234NOPExxxx", "x")  # RIFF but not WAVE


class _FakeResp:
    def __init__(self, content: bytes, status: int = 200):
        self.content = content
        self.status_code = status
        self.text = content.decode("utf-8", "replace")

    def raise_for_status(self) -> None:
        if self.status_code >= 400:
            raise RuntimeError(f"HTTP {self.status_code}")


def _install_fake_requests(monkeypatch, resp: _FakeResp) -> dict:
    """Inject a stub `requests` module that records the POST and returns `resp`."""
    calls: dict = {}

    def _post(url, json=None, timeout=None):
        calls["url"] = url
        calls["json"] = json
        calls["timeout"] = timeout
        return resp

    fake = types.ModuleType("requests")
    fake.post = _post
    fake.exceptions = types.SimpleNamespace(ConnectionError=ConnectionError)
    monkeypatch.setitem(sys.modules, "requests", fake)
    return calls


def test_openai_speech_backend_writes_valid_wav(tmp_path: Path, monkeypatch) -> None:
    _install_fake_requests(monkeypatch, _FakeResp(_wav_bytes(0.2)))
    out = tmp_path / "a" / "x.wav"
    OpenAiSpeechBackend(url="http://h/speech").synthesize("hi", out, voice="v", speed=1.0)
    assert out.exists()
    with wave.open(str(out), "rb") as w:
        assert w.getnframes() > 0


def test_openai_speech_backend_rejects_non_wav_200(tmp_path: Path, monkeypatch) -> None:
    # A local server returning HTTP 200 with a JSON error body must NOT be written as WAV.
    _install_fake_requests(monkeypatch, _FakeResp(b'{"error":"bad voice"}'))
    out = tmp_path / "x.wav"
    with pytest.raises(RuntimeError):
        OpenAiSpeechBackend(url="http://h/speech").synthesize("hi", out, voice="v", speed=1.0)
    assert not out.exists()  # nothing garbage written to disk


def test_mlx_server_backend_rejects_non_wav_200(tmp_path: Path, monkeypatch) -> None:
    _install_fake_requests(monkeypatch, _FakeResp(b"<html>error</html>"))
    out = tmp_path / "x.wav"
    with pytest.raises(RuntimeError):
        MlxServerBackend(url="http://h/speech").synthesize("hi", out, voice="v", speed=1.0)
    assert not out.exists()


def test_mlx_server_backend_writes_valid_wav(tmp_path: Path, monkeypatch) -> None:
    _install_fake_requests(monkeypatch, _FakeResp(_wav_bytes(0.15)))
    out = tmp_path / "x.wav"
    MlxServerBackend(url="http://h/speech").synthesize("hi", out, voice="v", speed=1.0)
    with wave.open(str(out), "rb") as w:
        assert w.getnframes() > 0
