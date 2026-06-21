import wave
from pathlib import Path

import numpy as np
import pytest

from readalong.audio import analyze_wav, concat_wavs, normalize_silences, wav_duration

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


def test_wav_duration(tmp_path: Path) -> None:
    p = tmp_path / "a.wav"
    _write(p, [(1.5, True)])
    assert abs(wav_duration(p) - 1.5) < 1e-6


def test_concat_wavs_sums_durations(tmp_path: Path) -> None:
    a, b, out = tmp_path / "a.wav", tmp_path / "b.wav", tmp_path / "out.wav"
    _write(a, [(1.0, True)])
    _write(b, [(0.5, True)])
    concat_wavs([a, b], out)
    assert abs(wav_duration(out) - 1.5) < 1e-3


def test_concat_wavs_empty_raises(tmp_path: Path) -> None:
    with pytest.raises(ValueError):
        concat_wavs([], tmp_path / "out.wav")


def test_concat_wavs_format_mismatch_raises(tmp_path: Path) -> None:
    a, out = tmp_path / "a.wav", tmp_path / "out.wav"
    _write(a, [(1.0, True)])
    # different sample rate -> mismatch
    odd = tmp_path / "odd.wav"
    with wave.open(str(odd), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(np.zeros(16000, dtype=np.int16).tobytes())
    with pytest.raises(ValueError):
        concat_wavs([a, odd], out)


def test_concat_wavs_creates_output_parent(tmp_path: Path) -> None:
    a = tmp_path / "a.wav"
    _write(a, [(0.5, True)])
    out = tmp_path / "nested" / "deep" / "out.wav"
    concat_wavs([a], out)
    assert out.exists()


def test_analyze_empty_wav(tmp_path: Path) -> None:
    p = tmp_path / "empty.wav"
    _write(p, [])  # zero frames
    info = analyze_wav(p)
    assert info["duration_seconds"] == 0.0
    assert info["silent_ratio"] == 1.0
    assert info["long_silences"] == []


def test_analyze_reports_leading_and_trailing_silence(tmp_path: Path) -> None:
    p = tmp_path / "edges.wav"
    _write(p, [(0.6, False), (0.5, True), (0.6, False)])
    info = analyze_wav(p)
    assert info["leading_silence_seconds"] >= 0.4
    assert info["trailing_silence_seconds"] >= 0.4


def test_analyze_silence_never_exceeds_duration(tmp_path: Path) -> None:
    # Clip length not a multiple of the analysis window: the final partial window must
    # not make reported silence overshoot the real duration.
    p = tmp_path / "partial.wav"
    n = SR + 137  # ~1.006s, last window partial, fully silent
    with wave.open(str(p), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(np.zeros(n, dtype=np.int16).tobytes())
    info = analyze_wav(p)
    assert info["leading_silence_seconds"] <= info["duration_seconds"] + 1e-9
    assert info["trailing_silence_seconds"] <= info["duration_seconds"] + 1e-9
    for s in info["long_silences"]:
        assert s["end"] <= info["duration_seconds"] + 1e-9


def test_normalize_silences_writes_to_distinct_output_even_without_changes(tmp_path: Path) -> None:
    # mostly-voiced clip with no over-long gaps: nothing to compress, but a distinct
    # output_path must still be produced so callers can rely on the file existing.
    src, out = tmp_path / "in.wav", tmp_path / "out.wav"
    _write(src, [(1.0, True)])
    info = normalize_silences(src, out, max_internal_silence=0.6, edge_silence=0.08)
    assert info["normalized"] is False
    assert out.exists()
    assert abs(wav_duration(out) - 1.0) < 1e-2
