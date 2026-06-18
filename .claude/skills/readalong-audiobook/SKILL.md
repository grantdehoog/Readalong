---
name: readalong-audiobook
description: Use when the user wants to generate/produce an audiobook (audio + synced text) for the Readalong tvOS app from a PDF/text/EPUB — covers the readalong CLI, TTS/LLM model choices, voices/presets, the sync.json timing format, and assembling a readalong.json package. Trigger on "make an audiobook", "render this book for Readalong", "create a read-along package".
---

# Readalong audiobook production

This repo ships a Python CLI (`readalong`) that turns a PDF/text file into an
audiobook: it extracts text, synthesizes narration with a TTS backend, and emits
per-segment timing in `sync.json`. The Readalong tvOS app then plays the audio
and highlights the active line/sentence using that timing. Your job is to drive
the CLI and assemble the final `readalong.json` **package** the app imports.

## Overview of the pipeline

```
input.pdf/.txt --> [extract text] --> [chunk into parts] --> [subdivide by sync-unit]
              --> [optional LLM markup] --> [TTS synthesize] --> per-part WAVs
              --> book.wav + manifest.json + sync.json   ==>  assemble readalong.json
```

One `render` run produces one chapter's deliverables (`book.wav` + `sync.json`).
Run it once per chapter, then hand-write a `readalong.json` that lists the
chapters and the human-readable model/voice metadata the app displays.

## Setup

```bash
pip install -e .          # exposes the `readalong` console script
readalong models list     # see TTS + LLM model targets
```

`readalong <subcommand>` and `python -m readalong.cli <subcommand>` are
equivalent. Subcommands: `render`, `narrate`, `prepare`, `package`, `models`,
`sample`, `inspect-audio`. For the quickest book → importable package path, see
`references/make-a-book.md`.

## End-to-end workflow

1. **Pick a model + voice/preset.** See "When to use each model" below.
2. **Render each chapter.** Use `--page-start`/`--page-end` (1-based) to isolate
   a chapter in a PDF, or `--chapter-mode chapters` to auto-split. Use
   `--sync-unit sentence` for the nicest line-by-line highlight.
3. **Sanity-check timing** with `inspect-audio` (optional) and confirm
   `sync.json` segment `start`/`end` look right.
4. **Assemble `readalong.json`** in a package folder containing the referenced
   WAV + sync files (+ optional cover). One `chapters[]` entry per chapter.
5. **Deliver**: zip the folder or host it so the Apple TV can download by URL.

### Example A — East of Eden, chapter 1, sentence-synced (recommended Qwen3 via openai-speech backend)

The recommended high-quality target is Qwen3-TTS 1.7B VoiceDesign. Qwen3 is not
a built-in backend, so serve it behind an OpenAI-compatible `/v1/audio/speech`
endpoint and point the `openai-speech` backend at it:

```bash
readalong render "East Of Eden.pdf" \
  --out out/eoe-ch01 \
  --page-start 1 --page-end 12 \
  --sync-unit sentence \
  --tts-backend openai-speech \
  --speech-url http://127.0.0.1:8000/v1/audio/speech \
  --speech-model qwen3-tts-17b-mlx \
  --voice "Warm mature literary narrator" \
  --preset audiobook \
  --trim-silence
```

### Example B — same chapter via the `command` backend (any CLI TTS)

If your Qwen3 runtime is a command-line tool, use the `command` backend with a
template (placeholders: `{input} {output} {output_dir} {output_stem} {voice} {speed} {model}`):

```bash
readalong render "East Of Eden.pdf" \
  --out out/eoe-ch01 \
  --page-start 1 --page-end 12 \
  --sync-unit sentence \
  --tts-backend command \
  --tts-command "qwen3-tts --in {input} --out {output} --voice {voice} --speed {speed} --model {model}" \
  --tts-model-path hf_models/mlx-community__Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16 \
  --voice "Warm mature literary narrator" \
  --preset audiobook
```

### Example C — fast local draft with Kokoro

```bash
readalong render manuscript.txt --out out/draft \
  --tts-backend kokoro --voice af_heart --lang-code a \
  --sync-unit sentence --preset audiobook
```

Each run writes `out/.../book.wav`, `manifest.json`, `sync.json`, plus per-part
`audio/*.wav` and `text/*.txt`. For the package, use `book.wav` and `sync.json`.

### Assembling the package

After rendering each chapter, combine them into a self-contained **`readalong/2`**
package (one combined WAV + `readalong.json` with inline timing) using the
`package` command — point it at the parent dir of your `chNN/` render folders:

```bash
readalong package out/east-of-eden --out package/east-of-eden \
  --title "East of Eden" --author "John Steinbeck" \
  --model "Qwen3-TTS 1.7B VoiceDesign" --voice "Warm mature literary narrator" \
  --accent "#65D1FF"
```

`model` and `voice` are **display strings** the app surfaces as the reading's
metadata — match what you actually used (model from the registry's friendly name,
voice from the preset/voice). The command does not add a cover; drop a
`cover.jpg` into the package folder and add `"cover": "cover.jpg"` to
`readalong.json` (cover specs: **1000×1420 portrait PNG/JPG, ≤ 5 MB**).

The legacy hand-assembled **`readalong/1`** form (a folder with `readalong.json`
plus a `book.wav` + `sync.json` per chapter) is still supported. See
`references/make-a-book.md` for the full end-to-end walkthrough and
`references/package-format.md` for both schemas and the cover specs.

## When to use each model

TTS (`--tts-backend` / served model):

- **kokoro** (`hexgrad/Kokoro-82M`) — small, fast, local; great for drafts and
  acceptable finals. Voices: `af_heart`, `af_bella`, `am_adam`, `bf_emma`,
  `bm_george`. Use `--lang-code a` (American) or `b` (British).
- **kokoro-mlx** — Kokoro on Apple Silicon (MLX).
- **qwen3-tts-17b-mlx** — **recommended high-quality target**, Apple Silicon.
- **qwen3-tts-06b** / **qwen3-tts-17b** — smaller Apache baseline / official
  custom-voice weights.
- **higgs-v3-tts-4b** — very large, expressive, **research/non-commercial only**.

Qwen3/Higgs are run via the `openai-speech` or `command` backend (only `kokoro`
and `debug` are first-class backends).

LLM markup (`--llm`, for `prepare` and `render` text cleanup/light prosody):

- **qwen35-4b-mlx** — recommended local LLM. Fallbacks: `qwen3-4b-mlx`,
  `qwen3-4b`. Large: `qwen36-27b-mlx-8bit`.
- Backends: `none` (default, no LLM), `openai`, `openai-completions`, `ollama`.

> **IMPORTANT — LLM temperature:** leave the LLM at its **default** temperature.
> Do **not** tune `--llm-temperature`; the default `0.2` is correct. Tuning it
> degrades narration markup.

Presets (`--preset`): `audiobook` (default, speed 0.92, restrained) · `calm`
(0.86, soft) · `expressive` (0.96, tags allowed). `--speed 0` uses the preset
speed; any positive `--speed` overrides it.

## References

- `references/make-a-book.md` — **start here**: the end-to-end CLI → importable
  `readalong.json` package walkthrough (incl. cover specs and the full schema).
  This is the page the tvOS upload "Make a book with the Readalong CLI" link
  points to.
- `references/cli.md` — every subcommand, flag, default, and output layout.
- `references/package-format.md` — `sync.json` and `readalong.json` schemas and
  assembly rules.
