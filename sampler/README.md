# Voice Lab — local TTS sampler

A tiny localhost web app for **auditioning narrator voices and models on your own
text** before committing to a full audiobook render. Upload a PDF (or text file),
pick a model and one or more voices, and listen to short clips side by side.

Every clip is produced by the real `readalong` CLI (`python -m readalong sample`),
so what you hear is exactly what the pipeline outputs — this is a front end, not a
re-implementation. It's designed in the same Liquid-Glass style as the Readalong
tvOS app (cyan/green blooms, dark glass panels).

## Run

Use the project venv so it can import `readalong` and resolve the CLI:

```bash
.venv314/bin/python sampler/server.py
# → http://127.0.0.1:8765/
```

Override the port with `PORT=9000 .venv314/bin/python sampler/server.py`.

## Using it

1. **Source text** — drop a PDF/`.txt`/`.md`, or just edit the pre-filled sample.
   For PDFs you can set a page range and excerpt length, then **Refresh excerpt**.
   The excerpt is editable; the exact text shown is what gets narrated.
2. **Model & voice** — pick a model card, toggle the voices you want to compare,
   and/or type your own (a short id like `am_adam`, or a free-text *voice design*
   prompt like "gravelly old sailor, slow"). Choose a style preset and speed.
3. **Render samples** — one clip per selected voice (rendered sequentially so heavy
   local models don't fight for memory). Results stack in **Comparison**, newest on
   top. Switch model and render again to compare across models.

## Models

Cards are probed for availability at load; unavailable ones show why.

| Card | Backend | Voices | Needs |
|---|---|---|---|
| Debug tones | `debug` | labels | nothing — instant sine tones to try the UI |
| Qwen3-TTS 0.6B | `command` (mlx_audio) | named (Chelsie, Ethan, Vivian) | `mlx_audio` + model downloaded |
| Qwen3-TTS 1.7B VoiceDesign | `command` (mlx_audio) | text descriptions | `mlx_audio` + model downloaded |
| Kokoro 82M | `kokoro` | named (af_heart…) | `pip install kokoro` |

Download MLX/Kokoro models with `readalong models download …` (see the top-level
[README](../README.md)). The Qwen command backends shell out to
`mlx_audio.tts.generate`; the server puts the venv's `bin/` on `PATH` so that
console script resolves.

## How it talks to the CLI

`POST /api/sample` builds and runs, per (model, voice):

```
python -m readalong sample --out out/sampler/jobs/<id> \
  --tts-backend <backend> --voices "<voice>" --preset <preset> \
  --text "<excerpt>" [--speed N] \
  [--tts-model-path <path> --tts-command "<mlx template>"]
```

then reads that job's `manifest.json` and returns the WAV URL plus duration and
silence metrics. Endpoints: `GET /api/config`, `POST /api/upload`,
`GET /api/excerpt`, `POST /api/sample`, `GET /api/audio`.

## Files & notes

- Server: [`server.py`](server.py) — stdlib only (`http.server`), no extra deps.
- UI: [`static/`](static/) — `index.html`, `styles.css`, `app.js`.
- Uploaded docs land in `sampler/uploads/` (gitignored); renders in
  `out/sampler/jobs/<id>/` (gitignored). Both are safe to delete.
- WAV only (no `ffmpeg` needed); browsers play it natively.
- Local-only: binds `127.0.0.1` and runs the CLI as subprocesses — don't expose it.
