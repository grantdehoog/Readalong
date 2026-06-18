# The LLM-judge narration pipeline

This is how Readalong turns raw book text into smooth, paragraph-synced audio. It
replaces the old approach (regex splits text into sentences → one TTS subprocess
per sentence, reloading the model each time), which was choppy and slow.

## Principles

1. **The LLM decides the splitting.** A local LLM ("the judge") reads the text and
   groups it into paragraph-sized narration chunks at natural boundaries — not a
   regex splitting on every `.`.
2. **The LLM cleans and tags — not regex.** The judge repairs PDF/OCR damage,
   removes page furniture (headers, page numbers, duplicated chapter labels), and
   formats each chunk for the target voice model. No brittle find-and-replace.
3. **The model stays loaded.** Both the LLM and the TTS model run as resident
   servers, so nothing reloads per chunk. TTS runs at ~2.5× realtime.
4. **Each voice model has its own tag system.** A per-model *voice profile* tells
   the judge exactly how to format/tag text for that model.

## The two resident servers

| Server | What | Start |
|---|---|---|
| LLM judge | `mlx_lm.server` serving an OpenAI `/v1/chat/completions` (default Qwen3.5 4B) | `python -m mlx_lm server --model <llm> --port 8080` |
| TTS | [`scripts/tts_server.py`](../scripts/tts_server.py) — loads an MLX TTS model once, serves `/v1/audio/speech` (incl. `instruct`) | `python scripts/tts_server.py --model <tts> --port 8123` |

[`scripts/render_book.py`](../scripts/render_book.py) starts both automatically if
they aren't already running.

**Why a custom TTS server** instead of `mlx_audio.server`: that server runs
inference on a worker thread, and the Qwen3-TTS VoiceDesign path calls `mx.eval`
there, crashing with *"There is no Stream(gpu, 0) in current thread"* (MLX streams
are thread-local). `tts_server.py` is single-threaded and loads + generates on the
main thread, which sidesteps the bug. Requests are sequential anyway.

## Voice profiles (per-model tag systems)

Defined in [`src/readalong/profiles.py`](../src/readalong/profiles.py). A profile
sets how the model is driven and injects model-specific instructions into the judge.

| Profile | Control | Tag system the judge uses |
|---|---|---|
| `qwen-voicedesign` | per-chunk `instruct` | A `@delivery:` directive per chunk (merged into the voice description) — e.g. `calm, reflective` → `tense, hushed`. Prose stays clean (model reads brackets literally). |
| `qwen-named` | named `voice` | Clean prose, no tags (delivery ignored). |
| `kokoro` | named `voice` | Clean prose, no tags. |
| `higgs` | inline | Sparse inline `<|emotion:…|>` / `<|prosody:…|>` tags in the prose. |

This is the mechanism behind "each voice model has a different tagging system."

## The judge protocol

The judge (see [`prompts.py`](../src/readalong/prompts.py) `JUDGE_SYSTEM_PROMPT` and
[`llm.py`](../src/readalong/llm.py) `prepare_chunks`) returns each chunk as:

```
@delivery: <3-6 word delivery note>
<clean narration prose for this chunk>
```

chunks separated by blank lines. `prepare_chunks`:

1. windows the source on paragraph boundaries (so the judge never splits a sentence
   across LLM calls),
2. parses `@delivery:`-led blocks (robust to the model not emitting other
   delimiters), strips any leaked markers, drops pure heading/section-number lines,
3. **merges small consecutive chunks to ~paragraph size** (`_merge_to_paragraphs`),
   since the model tends to over-split — this is what makes the audio smooth.

For `instruct` profiles the per-chunk delivery note is appended to the base voice
description, so every paragraph gets its own restrained emotion/pacing.

## Commands

- **`readalong narrate <input> --out <dir> --voice-profile <p> --llm openai --llm-url … --speech-url …`**
  Runs the whole pipeline for one text/PDF: judge → resident-server TTS per chunk →
  `manifest.json` + paragraph-level `sync.json` + `book.wav`.
- **`scripts/render_book.py [START END]`** Renders a book chapter-by-chapter: ensures
  both servers, extracts real chapters (skips TOC/front-matter), calls `narrate` per
  chapter into `out/east-of-eden/full/chNN/`, streams progress to `render.log` +
  `status.json`, resumable (finished chapters skipped).

## Output layout (per chapter)

```
chNN/
  _source.txt        raw chapter text fed to the judge
  text/NNNN.txt       exact prose narrated for each chunk
  audio/NNNN.wav      one WAV per paragraph chunk
  book.wav            full chapter, chunks concatenated
  manifest.json       per-chunk metadata + delivery + audio QA
  sync.json           paragraph-level {start,end,text,audio} timeline for the UI
```

## Packaging for the app (2 files, auto-generated)

`scripts/render_book.py` automatically assembles a **self-contained** `readalong/2`
package at the end of a run — exactly **two files** the tvOS app imports:

```
EastOfEden_readalong/
  EastOfEden.wav      one combined audio for the whole book
  readalong.json      metadata + every chapter's timing inline (no separate sync files)
```

Each chapter carries its inline (0-based) segments plus a `start` offset into the
combined audio, so the app plays one file but keeps per-chapter navigation. Build it
standalone with `readalong package <render-out-dir> --out <pkg> --title … --author …`.
Full schema: [package-format.md](../.claude/skills/readalong-audiobook/references/package-format.md).
