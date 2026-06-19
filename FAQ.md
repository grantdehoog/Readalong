# Readalong — Frequently Asked Questions

Readalong turns books you own into **read-along audiobooks**: narration that plays while
the current line highlights, Spotify/Apple-lyrics style, on a native **tvOS** app — plus
an open-source **Python pipeline** for making the books on your own computer.

This FAQ explains how to use it and the design and usage constraints behind it. It is a
living document; where a feature is a planned/foundation capability rather than something
that ships today, it is **labeled as such** so you always know what is real.

> **Two ways to make a book.** You can generate audiobooks **on the Apple TV** using your
> own cloud API key (the *Create* tab — see [§7](#7-how-do-i-create-an-audiobook)), or
> **on your computer** with the Python pipeline / the Claude skill (fully local MLX models,
> or the same cloud backend). Listening always happens in the tvOS app.

---

## Table of contents

1. [Pricing policy — what generation costs and the 20% upcharge](#1-pricing-policy)
2. [Terms of Service (summary)](#2-terms-of-service)
3. [Where the models run / model choices](#3-where-the-models-run--model-choices)
4. [What is done with your data](#4-what-is-done-with-your-data)
5. [How to download your voices](#5-how-to-download-your-voices)
6. [How to download your audiobooks](#6-how-to-download-your-audiobooks)
7. [How to create an audiobook](#7-how-do-i-create-an-audiobook)
8. [How to create / design a voice](#8-how-do-i-create--design-a-voice)
9. [How to reorganize your library](#9-how-do-i-reorganize-my-library)
10. [How to change artwork](#10-how-do-i-change-artwork)
11. [How to add a book (BYOB)](#11-how-do-i-add-a-book-byob)
12. [How to make a book on your own computer](#12-how-do-i-make-a-book-on-my-own-computer)
13. [How to change playback speed](#13-how-do-i-change-playback-speed)
14. [Privacy policy & data retention](#14-privacy-policy--data-retention)
15. [Accessibility](#15-accessibility)
16. [Troubleshooting](#16-troubleshooting)

---

## 1. Pricing policy

**Readalong itself is free, open-source software.** It does not sell you audiobooks,
voices, compute, or a subscription. When you *generate* an audiobook or a voice, that work
is performed by **your own cloud provider account** (Alibaba Cloud Model Studio, aka
**DashScope**), billed to **your own API key**. Nothing runs on a Readalong server, so
there is nothing for Readalong to bill you for — except one explicit, small surcharge
described below.

### The 20% upcharge — and why it's a core value

Before you spend anything, the app shows you a **cost estimate** for the generation, and
then adds a **flat 20% on top of the underlying cloud production cost**. That 20% is the
only money Readalong adds. The principle is deliberate: **you pay just above cost.** We
never mark generation up to a profit margin, and the surcharge is always shown explicitly
rather than buried.

Mechanically:

- **TTS (turning text into speech)** is billed by DashScope **per input character**.
- **The LLM "judge"** (which splits the book into clean paragraph-sized chunks, removes
  page furniture, and tags delivery) is billed **per token** — input and output priced
  separately.
- The app/CLI **estimates** both from the size of your text *before* you commit, then
  applies the 20% markup to the total. The estimate is the same one the shared helper
  [`src/readalong/pricing.py`](src/readalong/pricing.py) produces, so the app, the CLI,
  and this document agree.

> Prices are the **provider's**, not ours, and **can change at any time**. The estimate is
> an estimate, not a quote. The TTS per-character rate in particular is marked *“needs
> confirmation”* in the code until verified against DashScope's live billing page for your
> region.

### Worked example

A typical short novel is roughly **300,000 characters**. At DashScope's
`qwen3-tts-flash` rate (≈ **$0.013 per 1,000 characters**, i.e. $0.13 / 10k):

| Item | Amount |
|---|---|
| TTS — 300,000 chars × ~$0.013/1k | **≈ $3.90** |
| LLM judge — `qwen-plus` reading + chunking the text (≈ 75k in / 64k out tokens) | **≈ $0.11** |
| **Subtotal** (what DashScope charges your key) | **≈ $4.01** |
| **+ 20% Readalong upcharge** | + $0.80 |
| **Total you'd pay** | **≈ $4.81** |

A longer book (~600k chars, e.g. *East of Eden*) roughly doubles to **≈ $9.62**. TTS
dominates; the LLM judge is a small fraction. Numbers above are produced directly by the
pricing helper. The LLM figure is an approximation (token counts are estimated from
character count); the TTS figure is exact against the character count you generate.

**Keep test runs cheap.** When experimenting, generate a couple of chunks of one chapter
first (`--limit-chunks 2`, or `--dry-run` to preview the plan with **zero** TTS spend) so
you can hear a sample before committing a whole book. The local-MLX path
([§3](#3-where-the-models-run--model-choices)) costs **nothing** per character — only your
own electricity and a one-time ~48 GB model download.

---

## 2. Terms of Service

The full, authoritative legal text lives **in the app** (Settings → *Terms of Service*
and *Privacy Policy*; source in
[`Readalong/Readalong/Views/LegalView.swift`](Readalong/Readalong/Views/LegalView.swift)).
This is a plain-language summary.

- **BYOB — Bring Your Own Books.** Readalong ships with **no copyrighted catalog**. You
  add books by importing audiobook packages you create yourself. **Only add books you own,
  that you have permission to use, or that are in the public domain.**
- **No pirated or infringing content.** You may not use Readalong to import, store, or
  play pirated, illegal, or infringing material. You are **solely responsible** for every
  book you import and for having the rights to its text, audio, and artwork.
- **Your content, your responsibility.** Imported books live on your own Apple TV. Keep
  your own backups; removing the app or a book deletes that content from the device.
- **Bring your own API key.** Generating an audiobook uses a cloud provider **you**
  configure with **your own** API key. That usage is governed by the provider's own terms
  and pricing. Readalong does **not** supply, resell, or proxy that service, and any costs
  you incur there are yours.
- **Open-source, provided “as is.”** No warranty of any kind; to the maximum extent
  permitted by law the authors are not liable for damages arising from use.
- **Acceptable use.** Use Readalong lawfully and don't use it to violate others' rights.

---

## 3. Where the models run / model choices

**Nothing runs on the project's servers.** There is no Readalong backend that sees your
books. You choose where generation happens:

| | **Local (MLX)** | **Cloud (DashScope)** |
|---|---|---|
| Runs on | Your Mac (Apple Silicon) | Alibaba Cloud Model Studio, your key |
| Download | ~**48 GB** of models, once | Nothing |
| TTS model | Qwen3-TTS 1.7B VoiceDesign (and Kokoro, Higgs, etc.) | **`qwen3-tts-flash`** |
| LLM judge | Qwen3.5 4B (MLX) | **`qwen-plus`** (or `qwen-turbo` / `qwen-max`) |
| Cost | Free (your electricity) | Per character + per token, billed to your key |
| Privacy | Everything stays on-device | Text + any voice sample sent to DashScope |

- **Local** is the privacy-maximizing path: text and voice never leave your machine. It
  needs an Apple-Silicon Mac and the model download; it does not run on the Apple TV.
- **Cloud** needs no GPU and no download — just a DashScope key in
  `secrets/dashscope.env`. It is the path the Apple TV *Create* tab uses, and it's BYOB-cloud:
  your text/voice is sent to Alibaba under your key.

The TTS/LLM names shown on a book in the library (e.g. *“Qwen3-TTS 1.7B VoiceDesign”*) are
**display metadata** carried in the package — they tell you how that book was made.

---

## 4. What is done with your data

**Local-first, and nothing is sold.** Readalong has **no analytics, no tracking, no
advertising, and no third-party SDKs** that collect anything about you. There are no
Readalong servers that receive your reading data.

- **On your Apple TV:** your **listening progress, bookmarks, and settings** are stored
  locally (in `UserDefaults`; imported book files live in the app's Caches directory).
  They never leave the device unless you choose to sync.
- **Optional iCloud sync (foundation feature):** if enabled, progress and bookmarks can
  sync through **your own iCloud account** so your place follows you across devices — via
  Apple's iCloud under your account, **never** through any Readalong server.
  > This is built (`Readalong/Readalong/Model/CloudSync.swift`, NSUbiquitousKeyValueStore)
  > but requires the **iCloud Key-Value storage capability** to be enabled on the build.
  > Without it, the app works normally and sync is simply a no-op.
- **When you generate:** your **book text** (sent to the LLM judge and TTS) and any
  **reference voice sample** you provide are uploaded to **DashScope under your own key**,
  governed by Alibaba's privacy policy. Readalong does not store or receive a copy. Use the
  **local MLX** path if the text/voice must never leave your machine.
- **Adding a book over Wi-Fi** runs a *temporary* web server on your local network so a
  computer/phone on the same Wi-Fi can send files **directly to the Apple TV**. Those files
  go straight to your device and nowhere else.

---

## 5. How to download your voices

> **Foundation feature — intended design.** Voice *export* is part of the on-device voice
> workflow that is being built around the cloud backend (the `cloud_enroll.py` clone
> registry already exists on the computer side). The export format below is the intended
> shape; on the computer you can already assemble it by hand from the pieces the pipeline
> produces.

A **voice export** is designed to be everything needed to **re-clone that voice
elsewhere**:

- the **sample WAV** of the voice speaking,
- the **design prompt** used to create/steer it (the voice-design description and any
  per-delivery style), and
- the **enrollment id** (for a cloned voice — the DashScope voice id from
  `out/cloud-voices.json`).

With those three, the voice can be reproduced on another machine or account. On the
computer today, a cloned voice's id + model is stored in
[`out/cloud-voices.json`](out) (via `scripts/cloud_enroll.py`), and the sample WAV is the
reference clip you enrolled.

---

## 6. How to download your audiobooks

An **audiobook export** is the **readalong package** — the same self-contained bundle the
app imports:

- the **combined WAV** for the whole book, and
- **`readalong.json`** (metadata + every chapter's timing inline; schema `readalong/2`),
- plus the **cover image** if one is referenced.

On the **computer**, that package is exactly what the pipeline writes
(`out/<Book>/<Title>_readalong/`), so you already have a portable, re-importable copy.

> **On the Apple TV:** today the app's Settings → **Backup & Restore** exports your
> *progress, bookmarks, and settings* (not the audio files) as a small JSON envelope
> (`Readalong/Readalong/Model/BackupStore.swift`). Exporting a full audiobook *package*
> back off the TV is **intended design**, not yet shipped — keep the package the pipeline
> produced as your canonical copy.

---

## 7. How do I create an audiobook?

There are two paths.

### (a) On the Apple TV — the *Create* tab (intended design)

> **Foundation feature.** The legal/privacy copy already describes generation on the TV
> with your own key, and the cloud backend it relies on is fully built and verified. The
> *Create* tab UI itself is the **intended design** below; today the shipping app has
> **Library / Reading / Settings** tabs and importing is done via Wi-Fi upload
> ([§11](#11-how-do-i-add-a-book-byob)). Until the tab ships, generate on your computer
> ([§12](#12-how-do-i-make-a-book-on-my-own-computer)).

The intended flow:

1. Enter your **DashScope API key** once (stored on-device, sent only to DashScope).
2. Pick a book's text and a **voice** ([§8](#8-how-do-i-create--design-a-voice)).
3. Generate **chapter by chapter**, with a **cost estimate shown before you spend** and
   the explicit **+20%** surcharge ([§1](#1-pricing-policy)). Doing it per chapter lets you
   hear the result and stop any time.
4. The finished chapters assemble into the importable `readalong/2` package automatically.

### (b) On your computer — the Claude skill / Python pipeline

This works **today** and is the recommended path for power users or anyone keeping
everything local. The simplest cloud command:

```bash
.venv314/bin/python scripts/cloud_render.py book.txt \
  --out out/cloud-book --title "My Book" --author "Author" --voice narrator
# add --dry-run to preview the plan (no TTS spend), or --limit-chunks 2 for a cheap test
```

or fully local with the two resident model servers and `readalong narrate`. See
[§12](#12-how-do-i-make-a-book-on-my-own-computer), `docs/CLOUD.md`, `docs/PIPELINE.md`,
and the Claude skill **make-a-readalong-on-your-computer**.

---

## 8. How do I create / design a voice?

Readalong's voices come in a few flavors. Voice *design/creation UI on the Apple TV* is
**intended design** (it pairs with the *Create* tab); the underlying capabilities all
exist on the computer today.

- **Default voice presets.** A small, stable set of narrator voices with friendly names.
  On the cloud backend these map to real DashScope voices, e.g. `narrator`/`warm` → *Ethan*
  (the default audiobook voice), `warm-female` → *Cherry*, `calm` → *Serena*,
  `bright` → *Chelsie*, `deep` → *Vincent* (see
  [`src/readalong/cloud_tts.py`](src/readalong/cloud_tts.py) `VOICE_ALIASES`). Any real
  DashScope voice id also works directly.
- **Writing a custom voice-design prompt.** With the Qwen3-TTS *VoiceDesign* model you
  describe the voice in words — e.g. *“warm mature literary audiobook narrator, restrained,
  reflective, clear”* — and the LLM judge adds a short per-paragraph **delivery** note
  (*“calm, reflective, unhurried”*) so each paragraph gets its own restrained pacing
  ([`src/readalong/profiles.py`](src/readalong/profiles.py)).
- **Naming.** Give a designed or cloned voice a friendly name; cloned voices are saved
  under that name in `out/cloud-voices.json` and can be reused by name.
- **Cloning from a sample.** Provide ~10–20 s (max 60 s) of clean, continuous speech —
  mono WAV, ≥ 24 kHz, < 10 MB — and the cloud backend enrolls it into a reusable voice id:

  ```bash
  .venv314/bin/python scripts/cloud_enroll.py enroll out/my_voice.wav --name grant --test
  .venv314/bin/python scripts/cloud_render.py book.txt --out out/grant-book --voice grant
  ```

> **tvOS microphone constraint.** The **Siri Remote's microphone is not available to apps**
> on tvOS, so you cannot record a clean voice sample with the remote. To clone a voice for
> use on the Apple TV, **use AirPods**, or **record the sample on your phone / computer and
> upload it over Wi-Fi** ([§11](#11-how-do-i-add-a-book-byob)), then enroll it.

---

## 9. How do I reorganize my library?

In the shipping app today, the library shows your books and supports a **press-and-hold
(long-press) menu** on a book with:

- **Change Artwork…** (re-skin the cover — see [§10](#10-how-do-i-change-artwork)), and
- **Remove from Library** (for books you imported).

Books are currently listed **sorted alphabetically by title**
(`Readalong/Readalong/Model/Stores.swift`).

> **Intended design.** Manual reordering (press-and-hold a book to **drag it into a new
> position**) and explicit **sort options — alphabetical / reverse / recency** — are
> planned library enhancements and are **not yet shipped**. Today, ordering is automatic
> (alphabetical).

---

## 10. How do I change artwork?

Two ways, both reachable from the **press-and-hold → Change Artwork…** menu on a book
(`Readalong/Readalong/Views/CoverPickerView.swift`):

- **Palette re-skin.** Pick from curated color palettes (Cyan/Green, Sunset, Forest, Grape,
  Rose, Ocean, Ember, Mono). This generates a clean gradient cover with the title/author
  and sets the book's accent color. Works for **every** book (bundled or imported), is
  stored per-book on-device, and is reversible (*Reset to default*).
- **Custom cover upload over Wi-Fi.** Include a cover image when you add/import a book over
  Wi-Fi ([§11](#11-how-do-i-add-a-book-byob)). If you upload exactly one image that the
  manifest doesn't name, the app **auto-adopts** it as the cover.

**Cover specs** (enforced at import):

| Spec | Value |
|---|---|
| Dimensions | **1000 × 1420 px**, portrait (the app's **5:7** cover frame) |
| Format | PNG or JPG |
| Max size | **5 MB** (a larger cover is rejected) |

If you supply no cover, the app shows a generated gradient cover, so artwork is purely
cosmetic. A 2:3 (1000 × 1500) image works but is slightly cropped top/bottom.

---

## 11. How do I add a book (BYOB)?

You add books by importing a **readalong package** you created — Readalong has no store.
The easiest path needs **no hosting**:

1. On the Apple TV, open **Add a Book**. It shows a **URL** (and a QR code) for a small web
   server it runs on your local network (`Readalong/Readalong/Model/UploadServer.swift`,
   typically a port in the 8080–8099 range).
2. On a computer or phone **on the same Wi-Fi**, open that URL.
3. Drag your package files onto the page — **`readalong.json`** plus the **audio** (`.wav`),
   any **sync** JSON, and an optional **cover** — and import. The files go **straight to the
   Apple TV**, nowhere else.

(You can also **host** the package at a URL and let the app fetch `readalong.json` and the
files it references.)

**Correctly-formatted files.** The app imports a `readalong/2` package: one combined WAV +
a `readalong.json` carrying inline timing; legacy `readalong/1` (per-chapter WAV + sync) is
also accepted. See
[`.claude/skills/readalong-audiobook/references/package-format.md`](.claude/skills/readalong-audiobook/references/package-format.md).

> **The Apple TV imports finished audio packages, not raw PDFs.** You make the package on
> your computer ([§12](#12-how-do-i-make-a-book-on-my-own-computer)). That's where PDFs are
> handled.

### PDFs must contain real, extractable text

When you build a book from a PDF on the computer, the pipeline extracts text with `pypdf`
([`src/readalong/textio.py`](src/readalong/textio.py)). This requires the PDF to contain
**real, selectable text** — an **image-only scan** (a photo of each page) yields **empty or
garbage text**, because the pipeline does **no OCR**.

> **Heads-up (intended safeguard).** A **minimum-text check** — warning you when a PDF
> looks image-only (a low **characters-per-page** ratio, on the order of **~100 chars per
> page**) before you spend on generation — is a planned safeguard and is **not yet
> enforced** in the code. For now, **sanity-check the extracted text yourself**: run with
> `--dry-run` (or extract a couple of pages) and confirm you see real prose, not blanks.
> If your source is a scan, OCR it to a text layer first (or supply a `.txt`/`.epub`).

---

## 12. How do I make a book on my own computer?

This is the power-user / keep-everything-local path, and it works today. Use the **Claude
skill** *make-a-readalong-on-your-computer* (it walks you end-to-end), or the Python CLI
directly.

Quick orientation:

```bash
# one-time setup (Apple Silicon; verified on Python 3.14)
python3.14 -m venv .venv314 && source .venv314/bin/activate
python -m pip install -e ".[server]"

# CLOUD path — no model download, BYO DashScope key in secrets/dashscope.env:
.venv314/bin/python scripts/cloud_render.py book.txt \
  --out out/cloud-book --title "My Book" --author "Author" --voice narrator --dry-run   # preview, no spend

# LOCAL path — ~48 GB of MLX models, nothing leaves your machine:
.venv314/bin/python scripts/render_book.py 1 5       # render chapters 1–5
```

Both emit the same importable `readalong/2` package (combined WAV + `readalong.json`) you
then upload to the Apple TV ([§11](#11-how-do-i-add-a-book-byob)). Full details:
`docs/PIPELINE.md`, `docs/CLOUD.md`, and the skill
[`.claude/skills/readalong-cloud-or-local/SKILL.md`](.claude/skills/readalong-cloud-or-local/SKILL.md).

---

## 13. How do I change playback speed?

While listening, use the **speed control** on the transport bar
(`Readalong/Readalong/Audio/AudioController.swift`):

- **Quick cycle** through preset speeds — **0.5×, 0.75×, 0.9×, 1.0× (default), 1.1×,
  1.25×, 1.5×, 1.75×, 2.0×** — pressing the control steps to the next preset and wraps
  around.
- **Granular / press-and-hold control.** For fine control, Settings → *Playback speed*
  gives a stepper that nudges the rate in small **0.05 increments** across a wider range
  (**0.5× to 3.0×**), so you can dial in exactly the pace you want beyond the presets.

Speed currently resets to 1.0× when the app restarts.

---

## 14. Privacy policy & data retention

The full Privacy Policy is in the app (Settings → *Privacy Policy*). In short:

- **Collected about you: nothing.** No analytics, no tracking, no ads, **nothing sold or
  shared.**
- **Retention is on-device.** Progress, bookmarks, settings, and imported book files are
  stored on **your Apple TV**. They persist until you delete the book or the app. Removing
  the app or a book deletes that content from the device — keep your own package backups.
- **iCloud (optional, foundation feature):** if enabled, progress + bookmarks sync through
  **your** iCloud account; Readalong never sees it. Requires the iCloud capability enabled
  on the build ([§4](#4-what-is-done-with-your-data)).
- **Generation data leaves only to your provider.** Generating sends your text + any voice
  sample to **DashScope under your key**, under Alibaba's policy; Readalong keeps no copy.
  The **local MLX** path keeps everything on your machine.

---

## 15. Accessibility

Reading and accessibility options live in **Settings** (`Readalong/Readalong/Theme/Theme.swift`,
`Readalong/Readalong/Views/SettingsView.swift`):

- **Dyslexia-friendly font.** Choose the **OpenDyslexic** reading font (alongside System
  and Serif) — heavier, weighted letter bottoms that reduce visual flipping.
- **Font size.** Four steps — **S (0.85×), M (1.0×), L (1.18×), XL (1.38×)** — applied to
  the read-along text.
- **Sleep timer.** Cycle the sleep control through **off → 5 / 10 / 15 / 30 / 45 / 60
  minutes → End of chapter → off** (`Readalong/Readalong/Views/TransportBar.swift`). *End
  of chapter* lets the current chapter finish, then pauses.
- **Languages.** The app UI can be set to **System / English / Español / 中文** (applied on
  relaunch). *(Legal text is currently English-only; localization is in progress.)*
- **Focus mode + bookmarks.** A full-screen, distraction-free reading surface; bookmark the
  current spot and jump between bookmarks; a *“Volume is off”* indicator appears when system
  output is muted so you're never confused by silent playback.

---

## 16. Troubleshooting

**The book imported but the text is blank / nonsense.**
Your source PDF was likely an **image-only scan** — the pipeline does no OCR, so it
extracted no real text ([§11](#11-how-do-i-add-a-book-byob)). OCR the PDF to a text layer
first, or supply a `.txt`. Always preview with `--dry-run` before spending.

**A cover won't upload.**
Covers must be **PNG/JPG, ≤ 5 MB**, ideally **1000 × 1420** portrait. A larger file is
rejected at import ([§10](#10-how-do-i-change-artwork)).

**I can't see the Wi-Fi upload page.**
The computer/phone must be on the **same Wi-Fi network** as the Apple TV. Open the exact
URL the *Add a Book* screen shows (or scan the QR code). If it won't load, the port may be
busy — reopen the screen to get a fresh address.

**Generation is more expensive than I expected.**
Re-read [§1](#1-pricing-policy). The shown total includes the explicit **+20%**, but the
underlying per-character/per-token rates are **DashScope's** and can change. Always
`--dry-run` first and use `--limit-chunks` on a sample. For zero per-character cost, use the
**local MLX** path.

**I want everything to stay on my device.**
Use the **local MLX** pipeline ([§3](#3-where-the-models-run--model-choices)). The cloud
backend, by design, sends text/voice to DashScope under your key.

**“No DashScope API key found.”**
The cloud backend is BYOB — put your key in `secrets/dashscope.env`
(`DASHSCOPE_API_KEY=sk-...`) or export it in your environment
([`docs/CLOUD.md`](docs/CLOUD.md)). The key is never printed or logged.

**Voice cloning: the Siri Remote mic doesn't work.**
Correct — on tvOS the **Siri Remote microphone isn't available to apps**. Use **AirPods**,
or record a sample on your phone/computer and upload it over Wi-Fi, then enroll it
([§8](#8-how-do-i-create--design-a-voice)).

**My iCloud progress isn't syncing.**
iCloud sync is a **foundation feature** that requires the iCloud Key-Value capability
enabled on the build, and that you're signed into iCloud on the device. Without it the app
works normally; only cross-device sync is unavailable ([§4](#4-what-is-done-with-your-data)).

---

*This FAQ describes the app and pipeline as built, and clearly labels planned/foundation
features. Behavior is verified against the source; if something here drifts from the code,
the code wins — please open an issue.*
