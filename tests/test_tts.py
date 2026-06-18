import sys
import wave
from pathlib import Path

from readalong.tts import CommandBackend

SR = 24000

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
