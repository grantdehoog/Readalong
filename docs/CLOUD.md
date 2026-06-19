# Cloud backend — make an audiobook with NO local models

Readalong's default pipeline runs ~48 GB of local MLX models (LLM judge + TTS). This
doc covers the **cloud** alternative: produce a complete read-along audiobook using
**Alibaba Cloud Model Studio (DashScope)** under **your own API key** — no model
downloads, no GPU, no resident servers. The local path is unchanged; cloud is additive
and switchable.

It is **BYOB-cloud** (bring your own bill): every call is billed to your DashScope key.
DashScope bills TTS **per input character** and the LLM **per token**. The pipeline keeps
chunks paragraph-sized and never re-synthesizes, but you are spending real money — start
with `--limit-chunks` / `--dry-run` on a short excerpt.

> **Privacy note.** With the cloud backend, your **book text** (sent to the LLM judge and
> TTS) and any **reference voice** you enroll are uploaded to Alibaba Cloud under your own
> key, subject to Alibaba's terms and data policies. The local MLX path keeps everything
> on your machine — use it if the text/voice must not leave the device.

## 1. Credentials

Put your Model Studio credentials in a **gitignored** `secrets/dashscope.env`
(`KEY=VALUE` lines). Process environment variables override the file.

```
DASHSCOPE_API_KEY=sk-...
DASHSCOPE_API_HOST=<your-host>.aliyuncs.com
DASHSCOPE_OPENAI_BASE=https://<host>/compatible-mode/v1
DASHSCOPE_BASE=https://<host>/api/v1
DASHSCOPE_WORKSPACE_ID=ws-...
```

Only `DASHSCOPE_API_KEY` + `DASHSCOPE_API_HOST` are strictly required — the two API bases
are derived from the host if omitted. The key is **never printed or logged**; it is read
by [`readalong.cloud_config`](../src/readalong/cloud_config.py) and sent only as a
`Authorization: Bearer` header.

Verify the account works (a handful of tiny, ~20-character calls):

```bash
.venv314/bin/python scripts/cloud_verify.py            # TTS + LLM
.venv314/bin/python scripts/cloud_verify.py --enroll   # also voice cloning
```

## 2. Verified endpoints (this account)

| Capability | API | Model | Notes |
|---|---|---|---|
| **TTS** | `POST {DASHSCOPE_BASE}/services/aigc/multimodal-generation/generation` | `qwen3-tts-flash` | Body `{model, input:{text, voice, language_type}}`. Non-streaming returns `output.audio.url` (a 24 h WAV link); the client downloads it. 24 kHz / 16-bit / mono. |
| **LLM judge** | `POST {DASHSCOPE_OPENAI_BASE}/chat/completions` (OpenAI-compatible) | `qwen-plus` (also `qwen-turbo`, `qwen-max`) | Reuses the existing `--llm openai` path; just send the bearer key. |
| **Voice cloning** | `POST {DASHSCOPE_BASE}/services/audio/tts/customization` | `qwen-voice-enrollment` → `qwen3-tts-vc-2026-01-22` | Reference audio uploaded **inline as base64** (no public URL needed). Returns `output.voice` (a voice id), usable on its VC model. |

**Voices.** Friendly aliases map to real DashScope voices (see
[`cloud_tts.VOICE_ALIASES`](../src/readalong/cloud_tts.py)):

| alias | voice | | alias | voice |
|---|---|---|---|---|
| `narrator` / `warm` / `warm-male` / `storyteller` | Ethan | | `bright` | Chelsie |
| `warm-female` | Cherry | | `calm` | Serena |
| `deep` | Vincent | | | |

Any real DashScope voice id (Ethan, Cherry, Serena, Chelsie, Vincent, …) or an enrolled
clone name works directly too.

> **WAV header fix.** DashScope streams the result WAV with placeholder ~2 GB RIFF/`data`
> chunk sizes. The stdlib `wave` module (used by `audio.py` for duration/concatenation)
> trusts those and reports ~12-hour clips. The cloud client **re-encodes every clip to a
> canonical WAV** (`cloud_tts._canonicalize_wav`) so the rest of the pipeline reads honest
> timings. This is required for correct sync; don't bypass it.

## 3. Easiest path — `cloud_render.py` (book → package)

One command: read text/PDF → cloud LLM judge → cloud TTS → assemble a self-contained
`readalong/2` package (one combined WAV + `readalong.json` with inline timing) the tvOS
app imports.

```bash
# Preview the chunk plan WITHOUT spending TTS characters:
.venv314/bin/python scripts/cloud_render.py book.txt \
  --out out/cloud-book --title "My Book" --author "Author" --voice narrator --dry-run

# Real render (keep it short while testing):
.venv314/bin/python scripts/cloud_render.py "books/East Of Eden.pdf" \
  --out out/cloud-eoe --title "East of Eden" --author "John Steinbeck" \
  --voice narrator --llm-model qwen-plus \
  --page-start 9 --page-end 10 --max-chars 600 --limit-chunks 2
```

Output: `out/cloud-eoe/EastOfEden_readalong/` = `EastOfEden.wav` + `readalong.json`
(schema `readalong/2`). Useful flags: `--limit-parts`, `--limit-chunks`, `--page-start/end`,
`--chapter-mode {chapters,size,whole}`, `--max-chars`, `--tts-model`, `--llm-model`,
`--dry-run`. The DashScope key is taken from the env file automatically.

## 4. Drop-in cloud TTS server (use the cloud from the normal pipeline)

`scripts/cloud_tts_server.py` exposes the **same HTTP contract** as the local
`scripts/tts_server.py` (`GET /health`, `POST /v1/audio/speech` → WAV bytes). So the
existing `readalong narrate` / `render_book.py` flow can render against the cloud by just
pointing `--speech-url` at it — **no pipeline change**.

```bash
# 1) start the cloud TTS server (no local model loads)
.venv314/bin/python scripts/cloud_tts_server.py --port 8124

# 2) narrate against it, with the LLM judge ALSO on the cloud (OpenAI-compatible):
.venv314/bin/python -m readalong narrate book.txt --out out/book \
  --voice-profile qwen-voicedesign --base-voice narrator \
  --speech-url http://127.0.0.1:8124/v1/audio/speech \
  --llm openai \
  --llm-url "$DASHSCOPE_OPENAI_BASE/chat/completions" --llm-model qwen-plus \
  --llm-api-key "$DASHSCOPE_API_KEY"
```

`--llm-api-key` may be omitted — the CLI falls back to `$DASHSCOPE_API_KEY` then
`$OPENAI_API_KEY`. The server's `/v1/audio/speech` accepts `{input, voice, instruct,
model, speed, response_format}`; `instruct` is forwarded as a delivery directive, and
`speed` is accepted for compatibility but **not applied** (qwen3-tts-flash has no speed
knob — we don't silently alter audio length; it's surfaced in an `X-Speed-Ignored` header).

## 5. Cloud LLM judge directly

The judge is plain OpenAI-compatible chat. The exact invocation:

```
--llm openai \
--llm-url {DASHSCOPE_OPENAI_BASE}/chat/completions \
--llm-model qwen-plus \
--llm-api-key {DASHSCOPE_API_KEY}   # or rely on $DASHSCOPE_API_KEY
```

Pick `qwen-plus` (balanced), `qwen-turbo` (cheapest), or `qwen-max` (strongest). Verified:
`qwen-plus` returns clean paragraph chunks and strips page furniture (e.g. it dropped the
`Chapter 1` heading from the East of Eden excerpt and produced per-paragraph delivery
notes like *"calm, reflective, unhurried"*).

## 6. Voice cloning (narrate in your own voice)

Enroll a reference clip → get a reusable voice id, persisted locally to
`out/cloud-voices.json` (a small `name → {voice_id, model}` cache). Reference audio:
~10–20 s (max 60 s) of clean, continuous speech, mono WAV, ≥24 kHz, < 10 MB.

```bash
# enroll a local WAV under a friendly name (and synthesize a test clip)
.venv314/bin/python scripts/cloud_enroll.py enroll out/my_voice.wav --name grant --test

# list / delete local clones (add --server to also delete it on DashScope)
.venv314/bin/python scripts/cloud_enroll.py list
.venv314/bin/python scripts/cloud_enroll.py delete grant --server
```

Then narrate in that voice — both the render driver and the TTS server resolve a clone by
name (the server reloads `out/cloud-voices.json` on start):

```bash
.venv314/bin/python scripts/cloud_render.py book.txt \
  --out out/grant-book --title "My Book" --voice grant
```

Cloning uses the **Qwen** enrollment flavor (base64 upload), deliberately chosen over the
CosyVoice flavor (which needs a *publicly hosted* audio URL) so a purely local WAV can be
cloned with no object storage. Verified working on this account: enroll → voice id →
synthesize with the clone, end to end.

## 7. Cost & latency observed (tiny test calls)

| Call | Input | Latency | Output |
|---|---|---|---|
| TTS `qwen3-tts-flash` (Ethan) | 21 chars | ~2.1 s | 1.2 s WAV |
| LLM `qwen-plus` (judge ping) | 15 prompt tokens | ~1.1 s | 1 token |
| Full `cloud_render` (2 chunks) | 700 src chars → 706 TTS chars | ~17.6 s | 45 s audio, valid `readalong/2` package |
| Voice enroll + clone synth | 3.2 s reference clip | ~3.2 s enroll | reusable clone voice id |

Keep test runs to a few chunks. The combined-character/token counts above are what one
short excerpt costs.

## 8. Files

| File | What |
|---|---|
| [`src/readalong/cloud_config.py`](../src/readalong/cloud_config.py) | Load `secrets/dashscope.env` (env overrides file); build auth headers + endpoint URLs. |
| [`src/readalong/cloud_tts.py`](../src/readalong/cloud_tts.py) | DashScope TTS + voice-enrollment client; WAV canonicalization; voice aliases. |
| [`src/readalong/cloud_voices.py`](../src/readalong/cloud_voices.py) | Local `out/cloud-voices.json` clone registry. |
| [`scripts/cloud_tts_server.py`](../scripts/cloud_tts_server.py) | Drop-in cloud TTS server (same contract as `tts_server.py`). |
| [`scripts/cloud_render.py`](../scripts/cloud_render.py) | End-to-end book → `readalong/2` package on the cloud. |
| [`scripts/cloud_enroll.py`](../scripts/cloud_enroll.py) | Voice cloning CLI (enroll / list / delete). |
| [`scripts/cloud_verify.py`](../scripts/cloud_verify.py) | One-shot cheap verification of TTS / LLM / enrollment. |
