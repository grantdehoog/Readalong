# Make a book with the Readalong CLI

This is the guide the **"Make a book with the Readalong CLI →"** link on the
Apple TV upload page points to. It walks from a PDF/text file to a
`readalong.json` package you can drop into the upload page (or host at a URL) and
import into the Readalong tvOS app.

For the exhaustive flag-by-flag reference see [`cli.md`](cli.md); for the full
field-by-field schema see [`package-format.md`](package-format.md). This page is
the practical end-to-end path.

---

## 0. Install

```bash
pip install -e .          # exposes the `readalong` console script
readalong models list     # see TTS + LLM model targets
```

`readalong <subcommand>` and `python -m readalong.cli <subcommand>` are
equivalent. Subcommands: `render`, `narrate`, `prepare`, `package`, `models`,
`sample`, `inspect-audio`.

---

## 1. Render the narration

One `render` (or `narrate`) run produces **one chapter's** deliverables: a
combined `book.wav` plus a `sync.json` timeline (and per-segment `audio/*.wav` +
`text/*.txt`). Run it once per chapter.

```bash
readalong render "East Of Eden.pdf" \
  --out out/eoe-ch01 \
  --page-start 1 --page-end 12 \
  --sync-unit sentence \
  --tts-backend kokoro --voice af_heart
```

- `--page-start` / `--page-end` are **1-based, inclusive** — use them to isolate a
  chapter in a PDF, or `--chapter-mode chapters` to auto-split.
- `--sync-unit sentence` gives the crispest line-by-line highlight (`paragraph`
  is coarser; `part` highlights a whole chapter as one block).
- For the recommended high-quality narrator (Qwen3-TTS 1.7B VoiceDesign), serve
  it behind an OpenAI-compatible endpoint and use `--tts-backend openai-speech`,
  or drive a CLI tool with `--tts-backend command`. See `cli.md` / `SKILL.md`.

Sanity-check a render before packaging:

```bash
readalong inspect-audio out/eoe-ch01/book.wav
```

---

## 2. Assemble the package

### Recommended: `readalong/2` (self-contained, two files)

The `package` command combines every rendered chapter into **one combined WAV +
one `readalong.json`** with all timing inline. Point it at the parent dir of your
`chNN/` render folders (or list the chapter dirs explicitly):

```bash
readalong package out/east-of-eden \
  --out package/east-of-eden \
  --title "East of Eden" \
  --author "John Steinbeck" \
  --model "Qwen3-TTS 1.7B VoiceDesign" \
  --voice "Warm mature literary narrator" \
  --accent "#65D1FF"
```

`package` flags (from `src/readalong/cli.py`):

| Flag | Required | Notes |
|------|----------|-------|
| `inputs` (positional) | yes | A parent dir containing `chNN/` folders, or explicit chapter dirs (each with `book.wav` + `sync.json`). |
| `--out <dir>` | yes | Package output folder. |
| `--title <str>` | yes | Book title (display). |
| `--author <str>` | no | Author (display). |
| `--model <str>` | no | **Human-readable** model name shown as metadata (default `"Qwen3-TTS 1.7B VoiceDesign"`). |
| `--voice <str>` | no | **Human-readable** voice/preset name shown as metadata (default `"Warm mature literary narrator"`). |
| `--accent <hex>` | no | Accent color, default `"#65D1FF"`. |
| `--audio-name <name>` | no | Combined WAV filename (default `<Title>.wav`). |

Result — exactly two files:

```
package/east-of-eden/
  EastOfEden.wav      # one combined audio for the whole book
  readalong.json      # schema readalong/2, all timing inline
  cover.jpg           # optional — add it yourself (see step 3)
```

> `package` does **not** add a cover or set the `accent` from anything but the
> flag. Add the cover and edit `readalong.json` afterward (steps 3–4).

### Legacy: `readalong/1` (multi-file)

Still supported. Hand-assemble a folder with `readalong.json` + a `book.wav` and
`sync.json` per chapter under stable names. See the `readalong/1` schema and
assembly steps in [`package-format.md`](package-format.md).

---

## 3. Add a cover (optional)

The CLI never generates a cover — drop your own image into the package folder.

| Spec | Value |
|------|-------|
| Dimensions | **1000 × 1420 px**, portrait (matches the app's **5:7** cover frame, `height = width × 1.42`) |
| Format | **PNG or JPG** |
| Max file size | **5 MB** (enforced at import — a larger cover is rejected) |

A 2:3 (1000 × 1500) image also works but is slightly cropped top/bottom. If you
omit the cover, the app shows a generated gradient cover.

```bash
cp my-cover.jpg package/east-of-eden/cover.jpg
```

---

## 4. The full `readalong.json` schema

Whether `package` wrote it or you hand-wrote it, this is every field. Edit the
file to set `cover` (and tweak metadata) after running `package`.

```jsonc
{
  "schema": "readalong/2",                 // "readalong/2" (recommended) or "readalong/1"
  "title": "East of Eden",                 // required — display title
  "author": "John Steinbeck",              // display author
  "model": "Qwen3-TTS 1.7B VoiceDesign",   // human-readable model name (metadata)
  "voice": "Warm mature literary narrator",// human-readable voice/preset (metadata)
  "accent": "#65D1FF",                     // optional hex accent color
  "cover": "cover.jpg",                     // optional — 1000×1420 PNG/JPG ≤ 5 MB, in this folder
  "audio": "EastOfEden.wav",               // v2: one combined WAV for the whole book
  "duration": 1546.46,                     // v2: total seconds of `audio`
  "chapters": [
    {
      "title": "Chapter 1",                // chapter display title
      "start": 0.0,                        // v2: offset (s) of this chapter into `audio`
      "duration": 782.58,                  // chapter length (s)
      "segments": [                        // v2: inline timeline, 0-based within the chapter
        { "start": 0.0,  "end": 28.36, "text": "The Salinas Valley…" },
        { "start": 28.36, "end": 55.10, "text": "…" }
      ]
    }
  ]
}
```

Field reference:

| Field | Required | Schema | Meaning |
|-------|----------|--------|---------|
| `schema` | yes | both | `"readalong/2"` (recommended) or `"readalong/1"` (legacy). |
| `title` | yes | both | Display title. |
| `author` | no | both | Display author. |
| `model` | no | both | Human-readable model name shown as reading metadata. |
| `voice` | no | both | Human-readable voice/preset shown as reading metadata. |
| `accent` | no | both | Hex color (e.g. `"#65D1FF"`) for accent styling. |
| `cover` | no | both | Relative path to a PNG/JPG cover in the folder (**1000×1420 portrait, ≤ 5 MB**). |
| `audio` | v2 only | v2 | The single combined WAV for the whole book. |
| `duration` | no | v2 | Total seconds of `audio`. |
| `chapters[]` | yes | both | One entry per chapter, in order. |
| `chapters[].title` | yes | both | Chapter display title. |
| `chapters[].start` | v2 | v2 | Offset (s) of the chapter inside the combined `audio`. |
| `chapters[].duration` | no | v2 | Chapter length in seconds. |
| `chapters[].segments[]` | v2 | v2 | Inline timeline, **0-based within the chapter**: `{ start, end, text }` in seconds. |
| `chapters[].audio` | v1 | v1 | Relative path to that chapter's WAV. |
| `chapters[].sync` | v1 | v1 | Relative path to that chapter's `sync.json`. |

The app treats a manifest as **v2** when there is a top-level `audio` **and** the
first chapter has inline `segments`; otherwise it reads the **v1** per-chapter
`audio` + `sync` form. Don't mix the two within one manifest.

---

## 5. Import into the Apple TV app

Two ways:

1. **Wi-Fi upload (no hosting).** On the Apple TV, open Readalong's "Add a Book"
   screen — it shows a URL. Open that URL on a computer/phone on the same Wi-Fi,
   drag the package files (`readalong.json` + the audio + optional cover) onto the
   page, and tap **Upload & Import**. Readalong keeps only the files the manifest
   lists. This guide is the page that link opens.
2. **Host it.** Put the package folder at a URL and let the app fetch
   `readalong.json` (it pulls the referenced `audio` / `sync` / `cover` alongside).

For a `readalong/2` package you only need to upload the two files (`*.wav` +
`readalong.json`), plus the cover if you referenced one.
