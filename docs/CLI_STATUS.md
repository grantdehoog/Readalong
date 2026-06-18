# Audiobook CLI — Current State

_Status snapshot as of 2026-06-17._

> **The current recommended path is the LLM-judge `narrate` pipeline** — see
> [PIPELINE.md](PIPELINE.md). This document describes the underlying `readalong`
> CLI and the legacy direct-TTS `render`/`sample` backends, which `narrate` builds on.

The `readalong` CLI (Python package at [src/readalong](../src/readalong)) turns long
PDFs/text files into chunked narration audio plus `sync.json` timing metadata for
the Readalong tvOS / web read-along UI. It is functional and test-covered, with
pluggable TTS and LLM backends so a fast local model can be swapped for a heavier
audiobook-quality one.

## Maturity

- **Working today:** PDF/text extraction, chunking, multi-backend TTS synthesis,
  per-segment silence normalization, audio QA, `manifest.json` + `sync.json`
  output, model registry/download, and LLM prompt trials.
- **Tests:** 16 tests pass (`tests/test_audio.py`, `test_chunking.py`, `test_cli.py`,
  `test_textio.py`, `test_tts.py`) — `.venv314/bin/python -m pytest -q tests`.
- **Verified runs:** Kokoro (debug/sample), Qwen3-TTS 0.6B and 1.7B VoiceDesign via
  the `command`/MLX backend; East of Eden ch.1 rendered at sentence/paragraph sync.
- **Sync level:** sentence- and paragraph-level only. Word-level sync (forced
  alignment via WhisperX/MFA/MMS) is planned, not built.
- Package version `0.1.0`, requires Python ≥3.10 (verified on 3.14; system 3.9 is
  insufficient for current local TTS tooling).

## Commands

All live in [src/readalong/cli.py](../src/readalong/cli.py). Invoke as `readalong <command>`.

| Command | Purpose |
|---|---|
| `render <input>` | Full pipeline: extract → chunk → (optional LLM prep) → TTS → silence-fix → manifest/sync. |
| `narrate <input>` | LLM-judge pipeline (recommended): the LLM chunks/cleans/tags text, a resident TTS server narrates each paragraph chunk. See [PIPELINE.md](PIPELINE.md). |
| `package <inputs…>` | Assemble rendered chapters into a self-contained `readalong/2` package (one combined WAV + `readalong.json` with inline timing). |
| `sample` | Render short Moby Dick samples across a list of voices for A/B comparison. |
| `prepare <input>` | Run the LLM narration-prep prompt on one part **without** rendering audio (prompt trials). |
| `models list` | List the model registry (filter `--kind tts|llm|all`). |
| `models download <keys…>` | `snapshot_download` HF models to `--out` (default `hf_models`). |
| `inspect-audio <paths…>` | Analyze WAV duration, silent ratio, leading/trailing and long internal silences. |

## Backends

**TTS** (`--tts-backend`):
- `kokoro` — direct local Kokoro Python backend (fast, many voices). Default.
- `openai-speech` — any local OpenAI `/v1/audio/speech` server (e.g. Higgs/SGLang).
- `command` — generic shell template for MLX/Qwen/Fish CLIs. Placeholders:
  `{input} {output} {output_dir} {output_stem} {voice} {speed} {model} {max_tokens}`.
- `debug` — dependency-free sine WAVs for testing chunking/manifests.

**LLM preprocessing** (`--llm`): `none` (default), `openai`, `openai-completions`,
`ollama`. The LLM stage adds restrained paragraph breaks / TTS-safe normalization —
it must **not** summarize or modernize. Reasoning models need thinking off
(`--no-llm-think`, the default); see [PROMPTING_NOTES.md](PROMPTING_NOTES.md).

## Model Registry

From [src/readalong/model_registry.py](../src/readalong/model_registry.py):

- **TTS:** `kokoro`, `kokoro-mlx`, `qwen3-tts-06b`, `qwen3-tts-17b-mlx` (recommended
  quality target), `qwen3-tts-17b`, `higgs-v3-tts-4b` (expressive, non-commercial).
- **LLM:** `qwen35-4b-mlx` (recommended prep model), `qwen3-4b-mlx`, `qwen3-4b`,
  `qwen36-27b-mlx-8bit` (large, high-quality chapter prep experiments).

## Key Render Options

- Chunking: `--chapter-mode chapters|size|whole`, `--max-chars` (default 4500),
  `--limit-parts`, `--page-start` / `--page-end` (1-based, inclusive).
- Sync granularity: `--sync-unit part|paragraph|sentence`.
- Silence/QA (on by default): `--fix-silence`/`--no-fix-silence`,
  `--max-internal-silence` (0.6s), `--edge-silence` (0.08s), `--silence-threshold`,
  `--max-audio-seconds` (sizes `{max_tokens}` to curb runaway dead air),
  `--sanitize`/`--no-sanitize`, `--retry-degenerate` (re-synth near-silent segments).
- Output: `--mp3` (needs `ffmpeg`), `--no-combined` (skip full-book WAV/MP3),
  `--preset audiobook|calm|expressive`, `--speed`, `--voice`.

## Output Layout

Each render writes under `--out`:
- `text/*.txt` — exact text sent to TTS per segment.
- `audio/*.wav` (+ `*.mp3` with `--mp3`) — one file per segment.
- `book.wav` / `book.mp3` — combined full render (unless `--no-combined`).
- `manifest.json` — render metadata + per-segment audio QA (duration, silence,
  warnings for runaway/near-silent segments).
- `sync.json` — ordered `{start,end,text,audio}` timeline consumed by the UI.

Existing outputs live in `out/` (debug/Kokoro samples, Qwen 0.6B/1.7B samples, and
multiple East of Eden ch.1 experiments under `out/east-of-eden/`).

## Current Recommendation (M5 Pro, 48 GB)

- **First final narrator to try:** `qwen3-tts-17b-mlx`
  (`mlx-community/Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16`) via `--tts-backend command` + mlx-audio.
- **Fast fallback:** Kokoro.
- **Expressive research target:** `higgs-v3-tts-4b` via `openai-speech` (non-commercial).
- **LLM prep:** `qwen35-4b-mlx`.

## Companion: Voice Lab (GUI sampler)

[`sampler/`](../sampler/) is a stdlib-only localhost web app for auditioning voices/models
on your own text before a full render. It drives this CLI directly (`python -m readalong
sample` per model+voice) and is styled like the tvOS app. Run:
`.venv314/bin/python sampler/server.py` → http://127.0.0.1:8765/. See
[sampler/README.md](../sampler/README.md).

## Gaps / Next Steps

- Word-level sync via forced alignment (WhisperX / MFA / MMS) — not yet implemented.
- The `qwen-voiceplan` JSON markup mode is parsed but better suited to a future
  multi-speaker planner than direct TTS input.
- `--trim-silence` on `render` is deprecated (silence is normalized by default).
