# Prompting and Chunking Notes

The highest-leverage part of this project is preparing text before TTS. The TTS model should receive clean, continuous audiobook script text, not raw PDF extraction and not over-marked LLM output.

## Current Best Prompt Mode

Use `tts-script`.

It tells the LLM to:

- preserve the author's wording and sequence
- remove publisher/front-matter noise
- remove footnotes and footnote markers
- normalize obvious PDF/OCR extraction artifacts
- preserve quotation marks, em dashes, ellipses, semicolons, and interrupted dialogue
- avoid XML, JSON, markdown, bracketed stage directions, and model-specific tags
- split prose into smaller paragraphs around 60-140 words
- avoid splitting inside a sentence
- keep chunks continuous so each segment does not sound like a fresh cold read

## Why Smaller Chunks

Large chunks can cause padded audio, long pauses, and hard-to-debug failures. Very tiny chunks can sound disconnected. The current compromise is paragraph-sized TTS script chunks, with very short heading chunks merged into the next paragraph.

For read-along timing, use `--sync-unit paragraph` or `--sync-unit sentence`. For better narration, use paragraph chunks first; use sentence chunks when the UI needs tighter highlighting.

## The Audio-Gap Problem (measured)

Qwen3-TTS at 12 Hz emits ~8.34 codec tokens/sec, so a fixed `--max_tokens 1024` maps to exactly
122.88 s of audio. On a long/hard chunk the model sometimes never emits an end-of-speech token
and fills the whole budget with dead air. A real paragraph render showed two identical 122.88 s
WAVs, one with an **18.75 s internal silence** — that is the audible "gap." Sentence chunks did
not show this (durations varied naturally, no long silences).

Three defenses now run by default and were verified on this book:

1. **Per-chunk `{max_tokens}`** sized from the chunk length (`tts.py`), so a stuck generation is
   bounded to a few seconds of slack instead of ~123 s.
2. **Silence normalization** (`audio.normalize_silences`): trims edge silence to `--edge-silence`
   and compresses any internal pause over `--max-internal-silence` (0.6 s) while leaving natural
   short pauses. On the broken 122.88 s clip this removed ~25 s of dead air and dropped the 18.75 s
   gap to 0 — eight long silences became zero.
3. **TTS sanitizer** (`textio.sanitize_for_tts`) + tighter `tts-script` prompt: strips leaked
   markup/symbol-only lines/blank-line runs and forces terminal punctuation, since those are what
   make autoregressive TTS pause or run away in the first place.

Re-rendered East of Eden Ch.1: every sentence and every paragraph came back with **0 long
silences**; paragraphs that used to be 122.88 s are now 15–29 s.

Degenerate (near-silent) renders are detected and retried once, and any segment whose audio is
implausibly long for its text is flagged in `manifest.json` under `warnings`.

## 27B Prompt Trial

The downloaded `lmstudio-community/Qwen3.6-27B-MLX-8bit` model produced the best cleanup result so far. On an East of Eden Chapter 1 slice:

- source: 3501 chars
- prepared: 3501 chars
- similarity after whitespace normalization: 0.999
- XML-like tags: 0
- bracketed stage directions: 0
- source paragraphs: 2
- prepared paragraphs: 8

That is the target behavior: preserve the prose while making it more TTS-friendly.

## Commands Used

Start the large model:

```bash
.venv314/bin/mlx_lm.server \
  --model hf_models/lmstudio-community__Qwen3.6-27B-MLX-8bit \
  --host 127.0.0.1 \
  --port 8081 \
  --max-tokens 1800 \
  --temp 0.1
```

### Reasoning models: use the chat endpoint and keep thinking off

`Qwen3.6-27B` is a **reasoning model**. On the `/v1/completions` endpoint its chain-of-thought
can never be suppressed, so it spends the whole token budget "thinking" and returns empty
`prepared` text (a silent failure that produced 0-char output). Use the **chat** endpoint
(`--llm openai`, URL ending `/v1/chat/completions`). The CLI disables thinking by default
(`--no-llm-think`, sending `chat_template_kwargs.enable_thinking=false`); pass `--llm-think`
only for a non-reasoning model you want to let reason. If the prep ever returns empty, the CLI
now raises an actionable error instead of writing a blank file.

Prepare text with the 27B model:

```bash
MODEL_ID=$(curl -s http://127.0.0.1:8081/v1/models | .venv314/bin/python -c 'import json,sys; print(json.load(sys.stdin)["data"][0]["id"])')

.venv314/bin/readalong prepare "East Of Eden.pdf" \
  --out out/east-of-eden/ch1-prompts-27b \
  --page-start 8 \
  --page-end 11 \
  --chapter-mode whole \
  --part 1 \
  --trial-chars 3500 \
  --markup-mode tts-script \
  --llm openai \
  --llm-url http://127.0.0.1:8081/v1/chat/completions \
  --llm-model "$MODEL_ID" \
  --llm-temperature 0.05 \
  --llm-max-tokens 1600
```

Render prepared text through Qwen3-TTS. Silence is normalized by default (edge trim + internal
gap compression), and `{max_tokens}` is auto-sized per chunk so a stuck generation can't pad to
the ~123 s token ceiling. Prefer `--sync-unit sentence` for the tightest read-along highlight:

```bash
.venv314/bin/readalong render \
  out/east-of-eden/ch1-prompts-27b/0001-book-1-tts-script.prepared.txt \
  --out out/east-of-eden/ch1-27b-script-qwen17-sample-v2 \
  --chapter-mode whole \
  --sync-unit sentence \
  --tts-backend command \
  --tts-model-path hf_models/mlx-community__Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16 \
  --tts-command '.venv314/bin/mlx_audio.tts.generate --model {model} --instruct {voice} --speed {speed} --output_path {output_dir} --file_prefix {output_stem} --audio_format wav --max_tokens {max_tokens} < {input}' \
  --voice 'warm mature literary audiobook narrator, continuous, reflective, clear, no dramatic reset between passages' \
  --preset audiobook
```

Tune gap handling with `--max-internal-silence` (default 0.6 s, the longest pause kept inside a
segment), `--edge-silence` (default 0.08 s kept at each edge), and `--max-audio-seconds`
(default 45 s, the per-chunk ceiling used to size `{max_tokens}`). Disable with `--no-fix-silence`.

Inspect audio:

```bash
.venv314/bin/readalong inspect-audio \
  out/east-of-eden/ch1-27b-script-qwen17-sample-v2/audio \
  --out out/east-of-eden/ch1-27b-script-qwen17-sample-v2/audio-analysis.json
```
