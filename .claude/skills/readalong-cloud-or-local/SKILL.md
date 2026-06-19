---
name: readalong-cloud-or-local
description: Use when a user wants to produce a Readalong audiobook end-to-end ON THEIR OWN COMPUTER and needs help choosing and running the path — local MLX models (free, on-device, ~48 GB) vs the Alibaba DashScope cloud backend (BYO API key, billed per character/token). Covers picking the backend, the cost estimate + 20% upcharge and cheap dry-runs, preparing text/PDF (text-coverage caveat), choosing/designing/cloning a voice, running scripts/cloud_render.py or the local servers + `readalong narrate`, and assembling the importable readalong/2 package. Trigger on "make a Readalong book on my computer", "should I use local or cloud", "render a book with my DashScope key", "how much will generating this cost", "clone my voice for an audiobook". For the legacy `render`/sync.json mechanics and the full package schema, defer to the `readalong-audiobook` skill.
---

# Make a Readalong audiobook on your own computer (local or cloud)

This skill drives the **modern LLM-judge pipeline** end-to-end on the user's **own
machine**, and helps them choose between the two backends:

- **Local (MLX)** — runs Qwen TTS + a Qwen LLM judge on an Apple-Silicon Mac. **Free** per
  character, **fully on-device** (nothing leaves the machine), but needs a **~48 GB** model
  download and a capable Mac.
- **Cloud (DashScope / Alibaba Cloud Model Studio)** — same pipeline, every model call goes
  to the cloud under the **user's own API key**. **No GPU, no download**, but **billed per
  TTS character + per LLM token**, and the text/voice is **sent to Alibaba**.

Both produce the identical importable **`readalong/2`** package (one combined WAV +
`readalong.json`) the tvOS app imports.

> **Scope / no duplication.** The companion **`readalong-audiobook`** skill covers the
> legacy `render` command, the `sync.json` timing format, and the full `readalong.json`
> schema + cover specs. This skill is the **new pipeline + the cloud path + cost
> awareness**. For schema/field questions, read
> `../readalong-audiobook/references/package-format.md`; for every flag, read
> `../readalong-audiobook/references/cli.md`. Don't restate them here.

---

## 0. Decide the backend first (ask, don't assume)

Ask the user which path they want, or pick based on their constraints:

| Choose **local MLX** if… | Choose **cloud DashScope** if… |
|---|---|
| The text/voice **must not leave the machine** (privacy) | They don't want a ~48 GB download or lack a strong Mac |
| They have an Apple-Silicon Mac + the models downloaded | They already have / will get a **DashScope API key** |
| They want **zero per-character cost** | They want the fastest start and accept per-use billing |
| They're producing a lot and want it free | They want **voice cloning** without local model setup |

If unsure, **default to a cloud `--dry-run`** (it shows the plan and cost with **no spend**)
or a **local** run if models are already present. Confirm before spending real money.

---

## 1. One-time setup

```bash
python3.14 -m venv .venv314 && source .venv314/bin/activate
python -m pip install -U pip
python -m pip install -e ".[server]"     # CLI + resident model servers (mlx-audio, mlx-lm, fastapi…)
```

Apple's system Python 3.9 is too old; the repo is verified on **Python 3.14**. Run commands
with `.venv314/bin/python` (as the repo's docs do). `readalong models list` shows the model
targets; `readalong models download …` fetches local models (only needed for the local path).

---

## 2. Prepare the text / PDF

Both backends accept a **`.txt`** or a **PDF**. PDF text is extracted with `pypdf`
(`src/readalong/textio.py`).

> **Text-coverage caveat — verify before spending.** Extraction requires the PDF to contain
> **real, selectable text**. An **image-only scan** yields **empty/garbage** text because
> the pipeline does **no OCR**. There is currently **no automatic minimum-text warning** in
> the code — so **always preview** the extraction before generating:
> - For the cloud path, run with **`--dry-run`** (judge only, **no TTS spend**) and read the
>   printed chunk plan / character counts — if it's blank or nonsense, the PDF is a scan.
> - Or extract a couple of pages with `--page-start/--page-end` and eyeball the text.
> - If it's a scan, OCR it to a text layer first, or supply a clean `.txt`.

Use `--page-start` / `--page-end` (1-based, inclusive) to isolate a chapter, and
`--chapter-mode {chapters,size,whole}` to control splitting.

---

## 3. Choose / design / clone a voice

Voices are named; the cloud backend maps friendly aliases to real DashScope voices
(`src/readalong/cloud_tts.py` `VOICE_ALIASES`):

| alias | voice | | alias | voice |
|---|---|---|---|---|
| `narrator` / `warm` / `storyteller` | Ethan (default) | | `bright` | Chelsie |
| `warm-female` | Cherry | | `calm` | Serena |
| `deep` | Vincent | | | |

Any real DashScope voice id, or an enrolled clone name, also works (`--voice <name>`).

**Custom voice design** (Qwen VoiceDesign profile): the voice is a natural-language
description (e.g. *“warm mature literary audiobook narrator, restrained, reflective”*) and
the judge adds a short per-paragraph **delivery** note for restrained, paragraph-specific
pacing (`src/readalong/profiles.py`).

**Clone the user's own voice** (cloud only — base64 enrollment, no public hosting needed).
Reference clip: ~10–20 s (max 60 s) clean continuous speech, **mono WAV, ≥ 24 kHz, < 10 MB**:

```bash
.venv314/bin/python scripts/cloud_enroll.py enroll out/my_voice.wav --name grant --test
.venv314/bin/python scripts/cloud_enroll.py list           # see local clones (out/cloud-voices.json)
```

> **tvOS mic note** (for users planning to clone for the Apple TV app): the **Siri Remote
> microphone is not available to apps** on tvOS — record the sample on a phone/computer (or
> via AirPods) and enroll it here on the computer.

---

## 4A. Cloud path — `cloud_render.py` (BYO DashScope key)

**Credentials.** Put the key in a **gitignored** `secrets/dashscope.env`:

```
DASHSCOPE_API_KEY=sk-...
DASHSCOPE_API_HOST=<your-host>.aliyuncs.com
```

Only `DASHSCOPE_API_KEY` + `DASHSCOPE_API_HOST` are strictly required (the two API bases are
derived from the host). The key is **never printed or logged**. Verify the account with a
few tiny calls: `.venv314/bin/python scripts/cloud_verify.py` (add `--enroll` for cloning).

**Estimate the cost first (core value: estimate + 20%).** Before any real spend, show the
user the estimate and the explicit **+20% upcharge** with the shared helper
`src/readalong/pricing.py`:

```bash
.venv314/bin/python -c "
import sys; sys.path.insert(0, 'src')
from pathlib import Path
from readalong.pricing import estimate_book
from readalong.textio import read_input, normalize_text
text = normalize_text(read_input(Path('book.txt')))
e = estimate_book(text)
print(f\"{e['chars']:,} chars  TTS≈\${e['est_tts']:.2f}  LLM≈\${e['est_llm']:.2f}  \"
      f\"subtotal≈\${e['subtotal']:.2f}  total(+20%)≈\${e['total_with_markup']:.2f}\")
"
```

Tell the user this is **DashScope's** per-character (TTS) + per-token (LLM) cost **plus
Readalong's flat 20%**, billed to **their** key; the provider's rates can change, and the
TTS per-character rate in the helper is flagged *needs confirmation*. TTS dominates; the LLM
judge is a small fraction. (~300k-char novel ≈ $4 subtotal → ~$4.8 with markup.)

**Dry-run, then a cheap real test, then the book:**

```bash
# 1) preview the chunk plan with NO TTS spend (judge only):
.venv314/bin/python scripts/cloud_render.py book.txt \
  --out out/cloud-book --title "My Book" --author "Author" --voice narrator --dry-run

# 2) cheap real test — a couple of chunks from one page:
.venv314/bin/python scripts/cloud_render.py "books/East Of Eden.pdf" \
  --out out/cloud-eoe --title "East of Eden" --author "John Steinbeck" \
  --voice narrator --page-start 9 --page-end 9 --max-chars 600 --limit-chunks 2

# 3) the real render (drop the limits, or scope by pages/chapters):
.venv314/bin/python scripts/cloud_render.py "books/East Of Eden.pdf" \
  --out out/cloud-eoe --title "East of Eden" --author "John Steinbeck" --voice narrator
```

Useful flags: `--limit-parts`, `--limit-chunks`, `--page-start/--page-end`,
`--chapter-mode`, `--max-chars`, `--tts-model`, `--llm-model` (default `qwen-plus`),
`--dry-run`. Output: `out/cloud-eoe/EastOfEden_readalong/` = `EastOfEden.wav` +
`readalong.json` (`readalong/2`) — **already the importable package**. See `docs/CLOUD.md`.

---

## 4B. Local path — resident servers + `readalong narrate`

No money, nothing leaves the machine; needs the models downloaded.

**Easiest:** the book driver manages both model servers for you, chapter-by-chapter,
resumable:

```bash
.venv314/bin/python scripts/render_book.py 1 5        # chapters 1–5
tail -f out/east-of-eden/full/render.log              # live progress
```

It auto-assembles the `readalong/2` package at the end.

**Or drive a single text/PDF yourself** with the two resident servers running (loaded once,
never reloaded per chunk):

```bash
# 1) LLM judge (decides splitting, cleans, tags):
.venv314/bin/python -m mlx_lm server --model hf_models/mlx-community__Qwen3.5-4B-MLX-4bit --port 8080
# 2) resident TTS model:
.venv314/bin/python scripts/tts_server.py --model hf_models/mlx-community__Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16 --port 8123
# 3) narrate:
.venv314/bin/python -m readalong narrate book.txt --out out/book \
  --voice-profile qwen-voicedesign \
  --llm openai --llm-url http://127.0.0.1:8080/v1/chat/completions \
  --speech-url http://127.0.0.1:8123/v1/audio/speech
```

`narrate` writes `text/`, `audio/` (one WAV per chunk), `book.wav`, `manifest.json`, and a
paragraph-level `sync.json`. See `docs/PIPELINE.md`.

> **Hybrid option:** keep the LLM judge local (or cloud) but point TTS at the cloud with
> `scripts/cloud_tts_server.py` (same HTTP contract as `tts_server.py`) and
> `--speech-url http://127.0.0.1:8124/v1/audio/speech`. See `docs/CLOUD.md` §4.

---

## 5. Assemble the importable package (if not auto-built)

`cloud_render.py` and `render_book.py` already emit the `readalong/2` package. If you ran
`narrate` per chapter yourself, combine them:

```bash
.venv314/bin/python -m readalong package out/east-of-eden --out package/east-of-eden \
  --title "East of Eden" --author "John Steinbeck" \
  --model "Qwen3-TTS 1.7B VoiceDesign" --voice "Warm mature literary narrator" --accent "#65D1FF"
```

`--model` / `--voice` are **display strings** the app shows as metadata — match what was
actually used. Add a cover yourself (1000×1420 portrait PNG/JPG, ≤ 5 MB) and set
`"cover"` in `readalong.json`. Full schema + cover rules:
`../readalong-audiobook/references/package-format.md`.

---

## 6. Get it onto the Apple TV

The package is **two files** (`<Title>.wav` + `readalong.json`, plus an optional cover).
On the Apple TV open **Add a Book**, open the URL it shows on a computer/phone on the same
Wi-Fi, and drag the files on. (Or host the folder and let the app fetch `readalong.json`.)

---

## Cost & safety checklist (run through this before a real cloud render)

- [ ] Backend chosen with the user (local = free/on-device; cloud = billed/uploaded).
- [ ] For cloud: key is in **`secrets/dashscope.env`** (gitignored), `cloud_verify.py` passes.
- [ ] Text/PDF **previewed** — real prose, not an image-only scan (`--dry-run` or page peek).
- [ ] **Cost estimate shown** to the user via `pricing.py`, including the explicit **+20%**,
      and that rates are the provider's and can change.
- [ ] A **`--dry-run`** and a **`--limit-chunks`** sample were heard/checked before the full book.
- [ ] Voice chosen (preset / designed / cloned); for tvOS cloning, sample recorded off-remote.
- [ ] Output is a `readalong/2` package; user knows how to upload it over Wi-Fi.

## Key files

- `scripts/cloud_render.py` — cloud book → `readalong/2` package (BYO key).
- `scripts/cloud_enroll.py` / `scripts/cloud_verify.py` — voice cloning / account check.
- `scripts/cloud_tts_server.py` — drop-in cloud TTS server (same contract as `tts_server.py`).
- `scripts/render_book.py` / `scripts/tts_server.py` — local chapter driver / resident TTS.
- `src/readalong/pricing.py` — the shared cost estimator (estimate + 20% markup).
- `src/readalong/cloud_config.py`, `cloud_tts.py`, `cloud_voices.py` — cloud config/TTS/clones.
- `docs/CLOUD.md`, `docs/PIPELINE.md` — the authoritative backend + pipeline docs.
