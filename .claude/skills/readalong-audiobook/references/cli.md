# `readalong` CLI reference

Install once with `pip install -e .` (entry point `readalong = readalong.cli:main`).
Invoke as `readalong <subcommand>` or `python -m readalong.cli <subcommand>`.

All flags below are exactly those defined in `src/readalong/cli.py`. Do not
invent flags or values.

Subcommands: `render`, `narrate`, `prepare`, `package`, `models`, `sample`,
`inspect-audio`. The fastest path from a book to an importable package is
[`make-a-book.md`](make-a-book.md).

---

## Common options (shared by `render` and `sample`)

Added by `add_common_args`:

| Flag | Default | Notes |
|------|---------|-------|
| `--out <dir>` | (required) | Output directory. |
| `--tts-backend {kokoro,openai-speech,command,debug}` | `kokoro` | Synthesis backend. `kokoro` = local. `openai-speech` = OpenAI-compatible `/v1/audio/speech` server. `command` = run a CLI template. `debug` = no real audio. |
| `--voice <name>` | `af_heart` | Voice id/name passed to the backend. For Kokoro: `af_heart`, `af_bella`, `am_adam`, `bf_emma`, `bm_george`. For served Qwen3/Higgs, a human voice description. |
| `--lang-code <code>` | `a` | Kokoro language: `a`=American English, `b`=British English. |
| `--speech-url <url>` | `http://127.0.0.1:8000/v1/audio/speech` | `openai-speech` backend endpoint. |
| `--speech-model <name>` | `local-tts` | Model name sent to the `openai-speech` server. |
| `--tts-command "<template>"` | `""` | `command` backend shell template. Placeholders: `{input} {output} {output_dir} {output_stem} {voice} {speed} {model}`. |
| `--tts-model-path <path>` | `""` | Value substituted for `{model}` in `--tts-command`. |
| `--preset {audiobook,calm,expressive}` | `audiobook` | Narration preset (sets speed + style + whether prosody tags are allowed). |
| `--speed <float>` | `0.0` | Override preset speed. `0` (or any non-positive) = use preset speed. |
| `--llm {none,openai,openai-completions,ollama}` | `none` | LLM backend for text cleanup / light prosody markup. |
| `--llm-url <url>` | `http://127.0.0.1:8080/v1/chat/completions` | LLM endpoint. |
| `--llm-model <name>` | `local` | LLM model name. |
| `--llm-temperature <float>` | `0.2` | **Leave at default.** Do not tune this. |
| `--mp3` | off | Also write MP3 (requires ffmpeg). |
| `--no-combined` | off | Skip the combined full-book WAV/MP3. |

---

## `render <input> --out <dir> [opts]`

Extracts text from a `.pdf` or `.txt`, chunks it into parts, optionally
subdivides by sync unit, synthesizes each part, and writes per-part WAVs +
combined `book.wav` + `manifest.json` + `sync.json`.

`<input>` is the first positional arg (PDF or text path).

Render-specific flags (plus all common options above):

| Flag | Default | Notes |
|------|---------|-------|
| `--chapter-mode {chapters,size,whole}` | `chapters` | `chapters`=split on detected chapter boundaries; `size`=split by `--max-chars`; `whole`=one part. |
| `--max-chars <N>` | `4500` | Max characters per part (used by `size`, and caps part length). |
| `--limit-parts <N>` | `0` | Render only the first N parts (`0` = all). Good for previews. |
| `--page-start <N>` | `0` | 1-based PDF start page (`0` = from the beginning). |
| `--page-end <N>` | `0` | 1-based inclusive PDF end page (`0` = to the end). |
| `--sync-unit {part,paragraph,sentence}` | `part` | Granularity of sync segments. **`sentence`** = nicest line-by-line highlight. **`paragraph`** = coarser. `part` = whole chapter is one segment. |
| `--trim-silence` | off | Trim leading/trailing silence from each WAV. |
| `--silence-threshold <float>` | `300.0` | Amplitude threshold for silence trim/analysis. |

### Output layout (per `--out` dir)

```
<out>/
  text/0001-<slug>.txt        # prepared text per part
  audio/0001-<slug>.wav       # synthesized audio per part (+ .mp3 if --mp3)
  book.wav                    # combined full-book audio (unless --no-combined)
  manifest.json               # per-part metadata (index/title/voice/preset/duration/analysis)
  sync.json                   # timing segments for the tvOS app (see package-format.md)
```

For one chapter, feed `book.wav` and `sync.json` into the package.

### Examples

Preview the first 2 sentence-synced segments of a text file with Kokoro:

```bash
readalong render manuscript.txt --out out/preview \
  --sync-unit sentence --limit-parts 2 --tts-backend kokoro --voice af_heart
```

Render PDF pages 13-28 as one chapter, recommended Qwen3 via openai-speech:

```bash
readalong render "East Of Eden.pdf" --out out/eoe-ch02 \
  --page-start 13 --page-end 28 --sync-unit sentence \
  --tts-backend openai-speech --speech-url http://127.0.0.1:8000/v1/audio/speech \
  --speech-model qwen3-tts-17b-mlx --voice "Warm mature literary narrator" \
  --preset audiobook --trim-silence
```

---

## `package <inputs...> --out <dir> --title <T> [opts]`

Combines rendered chapters into a self-contained **`readalong/2`** package: one
combined WAV for the whole book + a `readalong.json` with all timing inline. Each
`<inputs>` is a render output folder (containing `book.wav` + `sync.json`); pass
the parent dir of `chNN/` folders and it auto-discovers them, or list chapter
dirs explicitly.

| Flag | Default | Notes |
|------|---------|-------|
| `inputs` (positional) | (required) | Parent dir of `chNN/` render folders, or explicit chapter dirs. |
| `--out <dir>` | (required) | Package output folder. |
| `--title <str>` | (required) | Book title (display). |
| `--author <str>` | `""` | Author (display). |
| `--model <str>` | `Qwen3-TTS 1.7B VoiceDesign` | Human-readable model name shown as metadata. |
| `--voice <str>` | `Warm mature literary narrator` | Human-readable voice/preset shown as metadata. |
| `--accent <hex>` | `#65D1FF` | Accent color. |
| `--audio-name <name>` | `<Title>.wav` | Combined WAV filename. |

Writes `<out>/<Title>.wav` + `<out>/readalong.json`. It does **not** add a cover
or fields beyond these flags — add the cover image and edit `readalong.json`
afterward (see [`make-a-book.md`](make-a-book.md) and [`package-format.md`](package-format.md)).

```bash
readalong package out/east-of-eden --out package/east-of-eden \
  --title "East of Eden" --author "John Steinbeck" \
  --model "Qwen3-TTS 1.7B VoiceDesign" --voice "Warm mature literary narrator"
```

---

## `prepare <input> --out <dir> [opts]`

Runs LLM narration-prep prompt trials (cleans text / adds light prosody markup)
on a single extracted part **without synthesizing audio**. Use it to preview how
the LLM rewrites a chapter before committing to a full render.

| Flag | Default | Notes |
|------|---------|-------|
| `--out <dir>` | (required) | Output directory. |
| `--chapter-mode {chapters,size,whole}` | `chapters` | Same as render. |
| `--part <N>` | `1` | 1-based extracted part number to prepare. |
| `--max-chars <N>` | `9000` | Max chars per part during extraction. |
| `--page-start <N>` / `--page-end <N>` | `0` / `0` | 1-based PDF page range. |
| `--trial-chars <N>` | `2500` | Cap text sent to the LLM for quick trials. |
| `--markup-mode <mode>` | `plain` | Markup ruleset (choices come from `MARKUP_RULES`; `plain` = no prosody tags). |
| `--target-tts <str>` | `Qwen3-TTS VoiceDesign` | Names the target engine in the prompt. |
| `--style <str>` | `restrained literary audiobook narration` | Narration style hint. |
| `--context <str>` | `""` | Extra context for the prompt. |
| `--llm {none,openai,openai-completions,ollama}` | `none` | LLM backend. |
| `--llm-url <url>` | `http://127.0.0.1:8080/v1/chat/completions` | |
| `--llm-model <name>` | `local` | |
| `--llm-temperature <float>` | `0.2` | **Leave at default.** |

Writes `<stem>.source.txt`, `<stem>.prepared.txt`, and `<stem>.json` (metadata).

---

## `models list|download`

```bash
readalong models list [--kind {all,tts,llm}]
readalong models download <keys...> [--out hf_models]
```

- `list` prints each registry entry: `key kind size_hint repo_id` + a usage line.
- `download` snapshots HF repos. With no keys (or `default`) it downloads the
  default set; `all` downloads everything. `--out` defaults to `hf_models`.

TTS keys: `kokoro`, `kokoro-mlx`, `qwen3-tts-06b`, `qwen3-tts-17b-mlx`
(recommended), `qwen3-tts-17b`, `higgs-v3-tts-4b` (research/non-commercial).
LLM keys: `qwen35-4b-mlx` (recommended), `qwen3-4b-mlx`, `qwen3-4b`,
`qwen36-27b-mlx-8bit`.

```bash
readalong models download qwen3-tts-17b-mlx qwen35-4b-mlx --out hf_models
```

---

## `sample [--voices a,b,c] [--text ...] --out <dir>`

Renders short Moby-Dick samples to compare voices side by side. Accepts all
common options. `--voices` defaults to
`af_heart,af_bella,am_adam,bf_emma,bm_george`. Always skips the combined book.

```bash
readalong sample --out out/voices --tts-backend kokoro \
  --voices af_heart,bf_emma,am_adam
```

---

## `inspect-audio <paths...> [--out f] [--silence-threshold F]`

Analyzes one or more WAV files (or directories, recursively) for duration,
silent ratio, long silences, and leading/trailing silence. Prints a summary line
per file; `--out` writes JSON. `--silence-threshold` defaults to `300.0`. Use it
to verify a render before packaging.

```bash
readalong inspect-audio out/eoe-ch01/book.wav
```
