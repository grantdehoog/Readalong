# Readalong

Readalong is a local prototype for turning generated audiobook audio plus sync metadata into a TV-friendly read-along experience. The goal is an Apple TV-style app where a reader can listen to an audiobook while the current sentence or line is highlighted, similar to a lyric viewer.

## What Exists

- A Python CLI that can extract text from PDFs/text files, generate chunked audio, inspect silence, and write `sync.json` timing files.
- A web prototype in `prototype/` that loads an audio file plus `sync.json`, displays synced text, and supports multiple books, cover images, speed controls, and line seeking.
- Local model downloads and sample outputs for Qwen/Kokoro/Higgs-style TTS experiments.

## Prototype Inputs

The app assumes the user already has:

- an audio file, such as WAV/MP3
- a `sync.json` file with timed text segments
- an optional book cover image

`sync.json` uses ordered segments with `start`, `end`, and display text, so the UI can highlight the active sentence/line during playback.

## Run

```bash
.venv314/bin/python -m http.server 8765
```

Then open:

```text
http://127.0.0.1:8765/prototype/
```

## Direction

The intended native app direction is tvOS/SwiftUI: large focusable controls, remote-friendly navigation, a library of books, and a lyric-style reading surface. Sentence-level sync works now; word-level sync should be added later through forced alignment tools such as WhisperX, Montreal Forced Aligner, or MMS forced alignment.
