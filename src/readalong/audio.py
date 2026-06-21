from __future__ import annotations

import subprocess
import wave
from pathlib import Path


def wav_duration(path: Path) -> float:
    with wave.open(str(path), "rb") as wav:
        return wav.getnframes() / float(wav.getframerate())


def concat_wavs(inputs: list[Path], output: Path) -> None:
    if not inputs:
        raise ValueError("No WAV inputs to concatenate")

    with wave.open(str(inputs[0]), "rb") as first:
        params = first.getparams()

    output.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(output), "wb") as out:
        out.setparams(params)
        for path in inputs:
            with wave.open(str(path), "rb") as wav:
                if wav.getparams()[:3] != params[:3]:
                    raise ValueError(f"WAV format mismatch for {path}")
                out.writeframes(wav.readframes(wav.getnframes()))


def analyze_wav(path: Path, silence_threshold: float = 300.0, window_seconds: float = 0.25) -> dict[str, object]:
    import numpy as np

    samples, sample_rate, sample_width = _read_pcm(path)
    if samples.size == 0:
        return {
            "duration_seconds": 0.0,
            "sample_rate": sample_rate,
            "sample_width": sample_width,
            "rms": 0.0,
            "peak": 0.0,
            "silent_ratio": 1.0,
            "long_silences": [],
            "leading_silence_seconds": 0.0,
            "trailing_silence_seconds": 0.0,
        }

    window = max(1, int(sample_rate * window_seconds))
    rms = _window_rms(samples, window)
    silent = rms < silence_threshold
    duration = samples.size / sample_rate
    # `_runs` measures the final (possibly partial) window as a full `window_seconds`, so a
    # trailing run can overshoot the real clip length. Clamp run ends to `duration` so reported
    # silences never exceed the audio (e.g. leading silence longer than the whole clip).
    runs = [(start, min(end, duration)) for start, end in _runs(silent, window_seconds)]
    long_silences = [
        {"start": round(start, 3), "end": round(end, 3), "duration": round(end - start, 3)}
        for start, end in runs
        if end - start >= 1.0
    ]
    leading = 0.0
    trailing = 0.0
    if runs and runs[0][0] == 0.0:
        leading = runs[0][1]
    if runs and abs(runs[-1][1] - duration) <= window_seconds * 1.5:
        trailing = duration - runs[-1][0]

    return {
        "duration_seconds": round(duration, 3),
        "sample_rate": sample_rate,
        "sample_width": sample_width,
        "rms": round(float(np.sqrt(np.mean(samples * samples))), 3),
        "peak": round(float(np.max(np.abs(samples))), 3),
        "silent_ratio": round(float(np.mean(silent)), 4),
        "long_silences": long_silences,
        "leading_silence_seconds": round(leading, 3),
        "trailing_silence_seconds": round(trailing, 3),
    }


def normalize_silences(
    input_path: Path,
    output_path: Path | None = None,
    silence_threshold: float = 300.0,
    edge_silence: float = 0.08,
    max_internal_silence: float = 0.6,
    window_seconds: float = 0.02,
    min_voiced_seconds: float = 0.25,
) -> dict[str, object]:
    """Trim leading/trailing silence to a small pad and compress over-long internal silences.

    This is the read-along gap fixer. Large TTS chunks (and runaway generations that hit the
    token cap) can contain multi-second internal dead air; concatenating many segments also
    stacks up leading/trailing silence. This rebuilds the waveform so that:

    - leading/trailing silence is capped at ``edge_silence`` seconds, and
    - any internal silence longer than ``max_internal_silence`` is shortened to that cap,
      while natural sub-cap pauses are left untouched (prosody preserved).

    Returns a dict describing what changed, including a ``near_silent`` flag for degenerate
    renders (effectively empty audio) so callers can retry or warn.
    """
    import numpy as np

    samples, sample_rate, sample_width = _read_pcm(input_path)
    info: dict[str, object] = {
        "normalized": False,
        "removed_start_seconds": 0.0,
        "removed_end_seconds": 0.0,
        "internal_gaps_compressed": 0,
        "removed_internal_seconds": 0.0,
        "near_silent": False,
        "voiced_seconds": 0.0,
    }
    n = samples.size
    if n == 0:
        info["near_silent"] = True
        return info

    window = max(1, int(sample_rate * window_seconds))
    rms = _window_rms(samples, window)
    voiced = rms >= silence_threshold
    voiced_idx = np.where(voiced)[0]
    voiced_seconds = float(voiced.sum()) * window_seconds
    info["voiced_seconds"] = round(voiced_seconds, 3)

    if voiced_idx.size == 0 or voiced_seconds < min_voiced_seconds:
        # Degenerate render: (almost) no speech. Collapse to a short pad and flag it so the
        # caller can retry; never leave multi-second dead air in the timeline.
        info["near_silent"] = True
        pad = np.zeros(int(edge_silence * sample_rate), dtype=samples.dtype)
        _write_pcm(output_path or input_path, pad, sample_rate, sample_width)
        info["normalized"] = True
        info["removed_start_seconds"] = round(n / sample_rate, 3)
        return info

    first = int(voiced_idx[0])
    last = int(voiced_idx[-1])
    voiced_start = first * window
    voiced_end = min(n, (last + 1) * window)
    edge_keep = int(edge_silence * sample_rate)
    max_gap = int(max_internal_silence * sample_rate)

    pieces: list[tuple[int, int]] = []
    lead_start = max(0, voiced_start - edge_keep)
    if voiced_start > lead_start:
        pieces.append((lead_start, voiced_start))

    gaps_compressed = 0
    removed_internal = 0
    i = first
    while i <= last:
        if voiced[i]:
            j = i
            while j <= last and voiced[j]:
                j += 1
            pieces.append((i * window, min(n, j * window)))
            i = j
        else:
            j = i
            while j <= last and not voiced[j]:
                j += 1
            start = i * window
            end = min(n, j * window)
            gap_len = end - start
            keep = min(gap_len, max_gap)
            if keep < gap_len:
                gaps_compressed += 1
                removed_internal += gap_len - keep
            pieces.append((start, start + keep))
            i = j

    trail_end = min(n, voiced_end + edge_keep)
    if trail_end > voiced_end:
        pieces.append((voiced_end, trail_end))

    kept = np.concatenate([samples[s:e] for s, e in pieces]) if pieces else samples[:0]
    removed_total = n - kept.size
    removed_start = max(0, voiced_start - edge_keep) / sample_rate
    removed_end = (n - trail_end) / sample_rate

    if removed_total < int(0.01 * sample_rate):
        # No meaningful change. Still honor an explicit, distinct output_path so callers can
        # rely on the output file existing.
        if output_path is not None and output_path != input_path:
            _write_pcm(output_path, samples, sample_rate, sample_width)
        return info

    _write_pcm(output_path or input_path, kept, sample_rate, sample_width)
    info["normalized"] = True
    info["removed_start_seconds"] = round(removed_start, 3)
    info["removed_end_seconds"] = round(removed_end, 3)
    info["internal_gaps_compressed"] = gaps_compressed
    info["removed_internal_seconds"] = round(removed_internal / sample_rate, 3)
    return info


def trim_wav(
    input_path: Path,
    output_path: Path | None = None,
    silence_threshold: float = 300.0,
    keep_seconds: float = 0.15,
    window_seconds: float = 0.05,
) -> dict[str, object]:
    import numpy as np

    samples, sample_rate, sample_width = _read_pcm(input_path)
    if samples.size == 0:
        return {"trimmed": False, "removed_start_seconds": 0.0, "removed_end_seconds": 0.0}

    window = max(1, int(sample_rate * window_seconds))
    rms = _window_rms(samples, window)
    active = np.where(rms >= silence_threshold)[0]
    if active.size == 0:
        return {"trimmed": False, "removed_start_seconds": 0.0, "removed_end_seconds": 0.0}

    keep = int(sample_rate * keep_seconds)
    start = max(0, int(active[0] * window) - keep)
    end = min(samples.size, int((active[-1] + 1) * window) + keep)
    removed_start = start / sample_rate
    removed_end = (samples.size - end) / sample_rate
    if removed_start < 0.01 and removed_end < 0.01:
        return {"trimmed": False, "removed_start_seconds": 0.0, "removed_end_seconds": 0.0}

    target = output_path or input_path
    _write_pcm(target, samples[start:end], sample_rate, sample_width)
    return {
        "trimmed": True,
        "removed_start_seconds": round(removed_start, 3),
        "removed_end_seconds": round(removed_end, 3),
    }


def convert_mp3(wav_path: Path, mp3_path: Path, bitrate: str = "128k") -> bool:
    cmd = [
        "ffmpeg",
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-i",
        str(wav_path),
        "-codec:a",
        "libmp3lame",
        "-b:a",
        bitrate,
        str(mp3_path),
    ]
    try:
        subprocess.run(cmd, check=True)
    except (FileNotFoundError, subprocess.CalledProcessError):
        return False
    return True


def _read_pcm(path: Path):
    import numpy as np

    with wave.open(str(path), "rb") as wav:
        sample_rate = wav.getframerate()
        sample_width = wav.getsampwidth()
        channels = wav.getnchannels()
        frames = wav.readframes(wav.getnframes())

    dtype = {1: np.uint8, 2: np.int16, 4: np.int32}.get(sample_width)
    if dtype is None:
        raise ValueError(f"Unsupported WAV sample width: {sample_width}")
    samples = np.frombuffer(frames, dtype=dtype).astype(np.float32)
    if sample_width == 1:
        samples -= 128
    if channels > 1:
        samples = samples.reshape(-1, channels).mean(axis=1)
    return samples, sample_rate, sample_width


def _write_pcm(path: Path, samples, sample_rate: int, sample_width: int) -> None:
    import numpy as np

    path.parent.mkdir(parents=True, exist_ok=True)
    if sample_width == 1:
        raw = np.clip(samples + 128, 0, 255).astype(np.uint8).tobytes()
    elif sample_width == 2:
        raw = np.clip(samples, -32768, 32767).astype(np.int16).tobytes()
    elif sample_width == 4:
        raw = np.clip(samples, -2147483648, 2147483647).astype(np.int32).tobytes()
    else:
        raise ValueError(f"Unsupported WAV sample width: {sample_width}")

    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(sample_width)
        wav.setframerate(sample_rate)
        wav.writeframes(raw)


def _window_rms(samples, window: int):
    import numpy as np

    values = []
    for start in range(0, samples.size, window):
        chunk = samples[start : start + window]
        values.append(float(np.sqrt(np.mean(chunk * chunk))) if chunk.size else 0.0)
    return np.asarray(values, dtype=np.float32)


def _runs(mask, step_seconds: float) -> list[tuple[float, float]]:
    runs: list[tuple[float, float]] = []
    start = None
    for i, value in enumerate(mask):
        if value and start is None:
            start = i
        elif not value and start is not None:
            runs.append((start * step_seconds, i * step_seconds))
            start = None
    if start is not None:
        runs.append((start * step_seconds, len(mask) * step_seconds))
    return runs
