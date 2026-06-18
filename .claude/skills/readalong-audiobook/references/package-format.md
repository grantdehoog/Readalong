# Package formats: `readalong.json` (v2 + v1) and `sync.json`

The Apple TV app imports a **`readalong.json`** package. Two schema versions exist:

- **`readalong/2` (recommended, default)** — **self-contained**: exactly **two
  files**, one combined `audio` (`.wav`) for the whole book + `readalong.json` with
  **all timing embedded inline**. No separate `sync.json` files. Generated
  automatically (`scripts/render_book.py` at end of run, or the `readalong package`
  command). The app keeps per-chapter navigation by seeking to each chapter's
  `start` offset inside the one audio file.
- **`readalong/1` (legacy, still supported)** — multi-file: `readalong.json` plus a
  separate `audio` (`.wav`) and `sync.json` per chapter.

`sync.json` is still emitted per render (one per `narrate`/`render` output dir) and
is the input the packager reads; a v2 package folds its contents inline.

---

## `readalong/2` (self-contained — recommended)

Two files: `<Title>.wav` (name set by `audio`) + `readalong.json`.

```json
{
  "schema": "readalong/2",
  "title": "East of Eden", "author": "John Steinbeck",
  "model": "Qwen3-TTS 1.7B VoiceDesign", "voice": "Warm mature literary narrator",
  "accent": "#65D1FF",
  "audio": "EastOfEden.wav",
  "duration": 1546.46,
  "chapters": [
    { "title": "Chapter 1", "start": 0.0,    "duration": 782.58,
      "segments": [ { "start": 0.0, "end": 28.36, "text": "The Salinas Valley…" }, … ] },
    { "title": "Chapter 2", "start": 782.58, "duration": 763.88,
      "segments": [ { "start": 0.0, "end": 50.22, "text": "…" }, … ] }
  ]
}
```

| Field | Meaning |
|-------|---------|
| `schema` | `"readalong/2"`. |
| `title` / `author` | Display strings. |
| `model` / `voice` | **Human-readable** model + voice names the app surfaces as metadata (see v1 table below). |
| `accent` | Optional hex color (e.g. `"#65D1FF"`) for app accent styling. |
| `cover` | Optional relative path to a cover image. See **[Cover art](#cover-art)** for required specs. |
| `audio` | The single combined WAV for the whole book (relative to the package folder). |
| `duration` | Total seconds of `audio`. |
| `chapters[].start` | Offset (s) of the chapter inside `audio` — lets the app navigate chapters within one file. |
| `chapters[].duration` | Chapter length in seconds. |
| `chapters[].segments[]` | Inline timeline, **0-based within the chapter** (`start`/`end` seconds, `text` shown on screen). |

Generate: `readalong package <render-out-dir> --out <pkg> --title … --author … --model … --voice …`
(or it's written automatically by `scripts/render_book.py`). Deliver = those 2 files.

---

## Cover art

The cover is **optional** and works the same in both schema versions: drop the
image into the package folder and point the manifest's `cover` field at it
(relative path, e.g. `"cover": "cover.jpg"`). The CLI does **not** generate a
cover — add it yourself.

| Spec | Value | Why |
|------|-------|-----|
| Dimensions | **1000 × 1420 px** (portrait) | The app draws covers at `height = width × 1.42` (a **5:7** portrait), so 1000 × 1420 fills the frame with no cropping or stretching. |
| Aspect ratio | **5:7 portrait** (≈ 0.71 : 1) | Matches `CoverView` exactly. A 2:3 (1000 × 1500) image still works but is slightly cropped top/bottom. |
| Format | **PNG or JPG** | Decoded with `UIImage`. |
| Max file size | **5 MB** | Enforced at import — a larger cover is rejected with a clear error. Covers are small artwork, not full-res photos. |

If no cover is supplied (or the `cover` field is omitted), the app shows a
generated gradient cover with the title/author, so a cover is purely cosmetic.

```jsonc
{
  "schema": "readalong/2",
  "title": "East of Eden",
  // …
  "cover": "cover.jpg",   // 1000×1420 portrait PNG/JPG, ≤ 5 MB, in the package folder
  "audio": "EastOfEden.wav",
  "chapters": [ /* … */ ]
}
```

---

## `sync.json` (produced by `render`)

Built by `build_sync` in `src/readalong/sync.py`. Segment count depends on
`--sync-unit` (`part` = one segment per chapter part, `paragraph`/`sentence` =
finer). Timings are sequential: each segment's `start` is the previous segment's
`end`, derived from real WAV durations.

```json
{
  "version": 1,
  "duration": 1843.221,
  "segments": [
    {
      "index": 1,
      "title": "Chapter 1 sentence 1",
      "start": 0.0,
      "end": 6.482,
      "duration": 6.482,
      "text": "out/eoe-ch01/text/0001-chapter-1-sentence-1.txt",
      "audio": "out/eoe-ch01/audio/0001-chapter-1-sentence-1.wav",
      "display_text": "To the east lay the Gabilan Mountains, light and gay..."
    }
  ]
}
```

Field meanings:

| Field | Type | Meaning |
|-------|------|---------|
| `version` | int | Schema version, currently `1`. |
| `duration` | float | Total seconds (sum of all segment durations). |
| `segments[]` | array | One entry per sync unit, in playback order. |
| `segments[].index` | int | 1-based segment index. |
| `segments[].title` | str | Human label (e.g. `"Chapter 1 sentence 3"`). |
| `segments[].start` / `.end` | float | Segment start/end **in seconds** within the chapter's audio. |
| `segments[].duration` | float | `end - start`. |
| `segments[].text` | str | Path to the prepared text file for the segment. |
| `segments[].audio` | str | Path to the per-segment WAV. |
| `segments[].display_text` | str | **The actual text shown on screen.** |

**How the tvOS app uses it:** during playback it reads `display_text` (falling
back to `text` if `display_text` is empty) and uses `start`/`end` to highlight
the active segment in sync with the audio. So `--sync-unit sentence` gives the
crispest line-by-line highlight; `paragraph` is coarser; `part` highlights the
whole chapter as one block.

> The `audio`/`text` paths in `sync.json` are the per-segment files from the
> render. The package itself references the **combined** `book.wav` per chapter
> (see below); the app uses `sync.json` purely for the `start`/`end`/`display_text`
> timeline against that combined audio.

---

## `readalong.json` (the package manifest you assemble)

A package is a **folder** containing `readalong.json` plus every wav/sync/cover
file it references (relative paths). After rendering each chapter, copy that
chapter's `book.wav` and `sync.json` into the folder under stable names and list
them here.

```json
{
  "schema": "readalong/1",
  "title": "East of Eden",
  "author": "John Steinbeck",
  "model": "Qwen3-TTS 1.7B VoiceDesign",
  "voice": "Warm mature literary narrator",
  "accent": "#65D1FF",
  "cover": "cover.jpg",
  "chapters": [
    { "title": "Chapter 1", "audio": "ch01.wav", "sync": "ch01.sync.json" },
    { "title": "Chapter 2", "audio": "ch02.wav", "sync": "ch02.sync.json" }
  ]
}
```

### Fields

| Field | Required | Meaning / rule |
|-------|----------|----------------|
| `schema` | yes | Always `"readalong/1"`. |
| `title` | yes | Book title (display). |
| `author` | yes | Author (display). |
| `model` | yes | **Human-readable** model name the app surfaces as the reading's metadata. Must match what you actually used — use the registry's friendly name (e.g. `qwen3-tts-17b-mlx` -> `"Qwen3-TTS 1.7B VoiceDesign"`, `kokoro` -> `"Kokoro 82M"`). |
| `voice` | yes | **Human-readable** voice name the app displays. Must match what you used — the preset/voice (e.g. `"Warm mature literary narrator"`, or `"Kokoro af_heart"`). |
| `accent` | optional | Hex color (e.g. `"#65D1FF"`) for app accent styling. |
| `cover` | optional | Relative path to a cover image (e.g. `cover.jpg`) inside the package folder. See **[Cover art](#cover-art)** for required dimensions/format/size. |
| `chapters[]` | yes | One entry **per chapter**. |
| `chapters[].title` | yes | Chapter display title. |
| `chapters[].audio` | yes | Relative path to that chapter's WAV — the `book.wav` from its `render` run. |
| `chapters[].sync` | yes | Relative path to that chapter's `sync.json`. |

### Rules

- **One `chapters[]` entry per chapter.** Each render run = one chapter; rerun
  `render` (typically with a different `--page-start`/`--page-end`) for each.
- Each chapter points to a **WAV** (the combined `book.wav`) and its **`sync.json`**.
- `model` and `voice` are display strings only — fill them in to match the
  actual TTS model and voice/preset used, since the app shows them as metadata.
- All referenced paths are **relative to the package folder**.

### Assembly steps

For a 2-chapter book rendered into `out/eoe-ch01` and `out/eoe-ch02`:

```bash
mkdir -p package/east-of-eden
cp out/eoe-ch01/book.wav  package/east-of-eden/ch01.wav
cp out/eoe-ch01/sync.json package/east-of-eden/ch01.sync.json
cp out/eoe-ch02/book.wav  package/east-of-eden/ch02.wav
cp out/eoe-ch02/sync.json package/east-of-eden/ch02.sync.json
# optional cover
cp cover.jpg package/east-of-eden/cover.jpg
# then hand-write package/east-of-eden/readalong.json (schema above)
```

Resulting folder:

```
package/east-of-eden/
  readalong.json
  ch01.wav   ch01.sync.json
  ch02.wav   ch02.sync.json
  cover.jpg          # optional
```

### Delivery

For import, **zip the folder** or **host it** at a URL so the Apple TV can
download the package. The app fetches `readalong.json`, then the referenced
`audio`/`sync`/`cover` files alongside it.
