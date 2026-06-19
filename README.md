# Readalong

Turn long books (PDF/text) into **read-along audiobooks** — paragraph-synced audio
for a Spotify/Apple-style highlighting UI — and a native **tvOS** app to listen.

Narration is produced by an **LLM-judge pipeline**: a local LLM decides how the text
is split into paragraph-sized chunks, cleans it for speech, and tags each chunk for
the target voice model; a **resident** TTS model then narrates each chunk (loaded
once, never reloaded per segment). See [docs/PIPELINE.md](docs/PIPELINE.md).

## Repo map — what is what

| Path | What it is |
|---|---|
| [`src/readalong/`](src/readalong) | The Python CLI package (`readalong …`). Core commands: `narrate` (LLM-judge pipeline), `render`/`sample` (legacy direct TTS), `models`, `prepare`, `inspect-audio`. |
| [`scripts/tts_server.py`](scripts/tts_server.py) | **Resident TTS server** — loads an MLX TTS model once, serves `/v1/audio/speech`. |
| [`scripts/render_book.py`](scripts/render_book.py) | **Chapter-by-chapter book driver** — starts the model servers, runs `narrate` per chapter, streams progress, resumable. |
| [`sampler/`](sampler) | **Voice Lab** — localhost web app to audition voices/models on your own text. |
| [`Readalong/`](Readalong) | Native **tvOS app** (Xcode) — the read-along player. |
| [`prototype/`](prototype) | Original browser read-along prototype (audio + `sync.json`). |
| [`books/`](books) | Source books (PDF/text). |
| `hf_models/` | Downloaded model snapshots (gitignored). |
| `out/` | Render outputs (gitignored). |
| [`docs/`](docs) | [PIPELINE](docs/PIPELINE.md) · [CLOUD](docs/CLOUD.md) (no-local-models backend) · [CLI_STATUS](docs/CLI_STATUS.md) · [PROJECT](docs/PROJECT.md) · [PROMPTING_NOTES](docs/PROMPTING_NOTES.md). |
| [`tests/`](tests) | Unit tests (`pytest`). |

## Setup

```bash
python3.14 -m venv .venv314 && source .venv314/bin/activate
python -m pip install -U pip
python -m pip install -e ".[server]"      # CLI + resident model servers (mlx-audio, mlx-lm, fastapi…)
```

Apple system Python 3.9 is too old for the local model tooling; verified on Python 3.14.
Download models with `readalong models download …` (see [docs/CLI_STATUS.md](docs/CLI_STATUS.md)).

## Make an audiobook (the new pipeline)

The simplest path renders a book chapter-by-chapter and manages the model servers for you:

```bash
.venv314/bin/python scripts/render_book.py 1 5      # chapters 1–5
tail -f out/east-of-eden/full/render.log            # live progress
```

This auto-assembles a **self-contained 2-file package** the tvOS app imports —
`out/east-of-eden/EastOfEden_readalong/` = one combined `EastOfEden.wav` + a
`readalong.json` with all timing inline (schema `readalong/2`). Build one standalone
with `readalong package <render-dir> --out <pkg> --title … --author …`.

Or drive a single text/PDF yourself with the two servers running:

```bash
# 1) resident LLM judge (decides splitting, cleans, tags)
.venv314/bin/python -m mlx_lm server --model hf_models/mlx-community__Qwen3.5-4B-MLX-4bit --port 8080
# 2) resident TTS model (loaded once)
.venv314/bin/python scripts/tts_server.py --model hf_models/mlx-community__Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16 --port 8123
# 3) narrate
.venv314/bin/python -m readalong narrate book.txt --out out/book \
  --voice-profile qwen-voicedesign \
  --llm openai --llm-url http://127.0.0.1:8080/v1/chat/completions \
  --speech-url http://127.0.0.1:8123/v1/audio/speech
```

Each render writes `text/`, `audio/` (one WAV per paragraph chunk), `book.wav`,
`manifest.json`, and `sync.json` (paragraph-level timeline for the UI).

### …or with NO local models (cloud backend)

Don't want to download ~48 GB of models? Produce the same read-along package against
**Alibaba Cloud Model Studio (DashScope)** under **your own API key** — cloud LLM judge +
cloud TTS, no GPU, no model download. Put your key in `secrets/dashscope.env` (gitignored)
and run:

```bash
.venv314/bin/python scripts/cloud_render.py book.txt \
  --out out/cloud-book --title "My Book" --author "Author" --voice narrator
# (add --dry-run to preview the plan, or --limit-chunks 2 to keep a test cheap)
```

This emits the same self-contained `readalong/2` package the tvOS app imports. The cloud
backend also supports **voice cloning** (narrate in your own voice) and a drop-in cloud
TTS server you can point the normal pipeline's `--speech-url` at. It is BYOB-cloud: your
text/voice is sent to Alibaba under your key (the local path keeps everything on-device).
See **[docs/CLOUD.md](docs/CLOUD.md)**.

## Audition voices

```bash
.venv314/bin/python sampler/server.py     # http://127.0.0.1:8765/
```

See [sampler/README.md](sampler/README.md).
