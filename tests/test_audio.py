import wave
from pathlib import Path

import numpy as np

from readalong.audio import analyze_wav, normalize_silences

SR = 24000


def _write(path: Path, segments: list[tuple[float, bool]]) -> None:
    """Write a mono WAV from (seconds, voiced) segments. Voiced = tone, else silence."""
    parts = []
    for seconds, voiced in segments:
        n = int(seconds * SR)
        if voiced:
            t = np.arange(n)
            parts.append((8000 * np.sin(2 * np.pi * 180 * t / SR)).astype(np.int16))
        else:
            parts.append(np.zeros(n, dtype=np.int16))
    data = np.concatenate(parts) if parts else np.zeros(0, dtype=np.int16)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(data.tobytes())


def test_compresses_long_internal_silence(tmp_path: Path) -> None:
    src = tmp_path / "in.wav"
    out = tmp_path / "out.wav"
    # leading + speech + huge gap + speech + trailing
    _write(src, [(0.5, False), (0.4, True), (3.0, False), (0.4, True), (0.5, False)])

    before = analyze_wav(src)
    assert any(s["duration"] >= 1.0 for s in before["long_silences"])

    info = normalize_silences(src, out, max_internal_silence=0.6, edge_silence=0.08)
    after = analyze_wav(out)

    assert info["normalized"] is True
    assert info["near_silent"] is False
    assert info["internal_gaps_compressed"] >= 1
    # the 3.0s gap must be gone; nothing >= 1.0s remains
    assert after["long_silences"] == []
    assert after["leading_silence_seconds"] <= 0.2
    assert after["trailing_silence_seconds"] <= 0.2
    assert after["duration_seconds"] < before["duration_seconds"]


def test_natural_short_pauses_are_preserved(tmp_path: Path) -> None:
    src = tmp_path / "in.wav"
    out = tmp_path / "out.wav"
    # a 0.3s pause is under the cap and must survive
    _write(src, [(0.4, True), (0.3, False), (0.4, True)])
    info = normalize_silences(src, out, max_internal_silence=0.6, edge_silence=0.08)
    after = analyze_wav(out)
    assert info["internal_gaps_compressed"] == 0
    # roughly the same length: ~1.1s in, allow tolerance
    assert abs(after["duration_seconds"] - 1.1) < 0.15


def test_near_silent_render_is_flagged_and_collapsed(tmp_path: Path) -> None:
    src = tmp_path / "in.wav"
    out = tmp_path / "out.wav"
    _write(src, [(5.0, False)])  # pure silence = a failed/degenerate render
    info = normalize_silences(src, out, edge_silence=0.08)
    after = analyze_wav(out)
    assert info["near_silent"] is True
    assert after["duration_seconds"] < 0.5  # collapsed, no multi-second dead air
