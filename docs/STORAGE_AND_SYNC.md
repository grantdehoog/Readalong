# Saving & Syncing — Keeping It Off Your Servers

> Storage & cross-device sync architecture for Readalong. Research/planning doc, 2026-06-18. Grounds recommendations in the existing codebase (`Readalong/Readalong/`) and verified-current (2026) Apple platform limits. All figures cited to source URLs with access dates.

**TL;DR:** Transcode audio to **AAC/Opus** (cuts ~1–4 GB WAVs to ~100–300 MB). Sync a **tiny metadata-only manifest + progress + bookmarks via `NSPersistentCloudKitContainer` (CloudKit private DB)** — this lives in the *user's* iCloud, costs the developer nothing, and works on tvOS + iOS. Store the **large audio as a CKAsset in that same private DB** (re-downloadable into `Caches` on tvOS). Keep **BYOB upload** exactly as-is as the ingestion path. This survives the tvOS Caches purge, keeps audio off your servers, and preserves BYOB. The one real risk to design around is **iCloud free-tier (5 GB) exhaustion**.

## 1. The core tension: full-book audio is enormous

The current pipeline ships **uncompressed WAV** (`ReadalongPackage.audio` is a `.wav`; books live in `Caches/Readalong/Books`; `maxFileBytes = 4 GiB` in `UploadServer.swift`).

WAV (PCM) byte math — `bytes/sec = sampleRate × bytesPerSample × channels`:

| Config | Bytes/sec | 1 hour | 11-hour book |
|---|---|---|---|
| 22.05 kHz, 16-bit, mono (typical TTS) | ~44 KB/s | ~159 MB | **~1.7 GB** |
| 24 kHz, 16-bit, mono | ~48 KB/s | ~173 MB | **~1.9 GB** |
| 44.1 kHz, 16-bit, mono | ~88 KB/s | ~318 MB | **~3.4 GB** |
| 44.1 kHz, 16-bit, stereo | ~176 KB/s | ~635 MB | **~6.8 GB** |

Compressed-codec comparison (same 11-hr book):

| Codec | Typical bitrate | 11-hr size | vs WAV | Notes |
|---|---|---|---|---|
| WAV/PCM | ~384 kbps | ~1.9 GB | 1× | Current. Lossless, huge. |
| **AAC (.m4a)** | 64 kbps mono | **~310 MB** | ~6× smaller | Hardware-decoded on Apple silicon; gapless; best default. |
| AAC | 96 kbps mono | ~465 MB | ~4× | Higher fidelity. |
| **Opus** | 32–48 kbps mono | **~155–230 MB** | ~8–12× smaller | Best speech quality-per-bit; software-decoded on Apple platforms. |
| MP3 | 64 kbps mono | ~310 MB | ~6× | Universal but inferior to AAC/Opus at low bitrate; not gapless. |

**Recommendation: transcode to AAC 64 kbps mono (default), offer Opus as an option.** For speech, 64 kbps AAC vs PCM is inaudible to nearly all listeners, while WAV makes every downstream problem 6–12× worse (iCloud quota, download time, sync cost, BYOB transfer). Keep timing exact: transcoding adds encoder priming-delay — use an AVFoundation path that preserves gapless metadata and verify timeline drift < ~50 ms (one segment). BYOB stays codec-agnostic: accept WAV on upload, transcode-on-import to AAC.

## 2. Apple-native storage/sync options compared

### Verified 2026 limits and pricing

**CloudKit data size limits** (Apple, CloudKit Web Services Reference → Data Size Limits, accessed 2026-06-18): max record size (excl. assets) **1 MB**; max single **Asset field 50 MB** (documented web-services limit); max 200 operations/records per request. https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/PropertyMetrics.html

> Caveat on asset size: the 50 MB figure governs the documented web-services limit; the native `CKAsset` path tolerates larger in practice (Apple *recommends* up to ~250 MB). Design defensively: **chunk audio to ≤ ~50 MB per CKAsset** (chapter-sized) so you stay inside the documented limit on every platform incl. tvOS.

**CloudKit quota model — private DB is free to the developer** (Apple Developer Forums, Apple staff; accessed 2026-06-18): public DB scales per active user up to 1 PB assets / 10 TB DB / 200 TB transfer; **private database storage counts against the user's iCloud quota — the developer is never billed for it.** https://developer.apple.com/forums/thread/35633 · https://developer.apple.com/icloud/cloudkit/

**iCloud+ consumer pricing (US, 2026)** (Apple Support, accessed 2026-06-18): Free **5 GB**; 50 GB **$0.99/mo**; 200 GB **$2.99/mo**; 2 TB **$9.99/mo**; 6 TB **$29.99/mo**; 12 TB **$59.99/mo**. https://support.apple.com/en-us/108047

**Managed Apple Accounts (schools): 200 GB free iCloud each** (Apple, Overview of Managed Apple ID; accessed 2026-06-18). Students auto-signed-in with their school account; Apple acts as FERPA "school official" / COPPA-compliant processor. https://www.apple.com/education/docs/overview_of_managed_appleid.pdf · https://support.apple.com/guide/deployment-education/comply-with-privacy-laws-edua1173361f/web

**`NSUbiquitousKeyValueStore` limits** (accessed 2026-06-18): **1 MB total per app per user, max 1024 keys, ≤64-byte keys, single value ≤1 MB.** Exceeding any → write fails silently.

**tvOS persistent storage rules** (Apple Developer Forums incl. Apple staff; accessed 2026-06-18): "There is no persistent local storage for apps on Apple TV… all local storage can be purged before the next time a user opens the app." Apps get a small (~500 KB) guaranteed on-device budget; beyond that files live in **Caches**, purged under storage pressure when the app isn't running. `Documents`/`Application Support` are not usable on real hardware (Simulator-only — the trap already documented in `Stores.swift`). **CloudKit IS fully supported on tvOS**; `NSPersistentCloudKitContainer` mirrors to the private DB across iOS/tvOS sharing one container. https://developer.apple.com/forums/thread/18465 · https://developer.apple.com/documentation/coredata/nspersistentcloudkitcontainer

### Comparison table

| Option | Cost to developer | Privacy (off dev's servers?) | Works on tvOS? | Handles GB audio? | Offline | Complexity |
|---|---|---|---|---|---|---|
| **A. CloudKit private DB (+ CKAsset)** | **$0** (user's iCloud) | **Best** | **Yes** | **Yes** (chunk ≤50 MB) | Yes (cached) | Medium |
| B. iCloud Drive + KVS | $0 | Best | **Weak/No** (no doc model on tvOS) | Drive yes / KVS no | Yes | Med-High |
| C. On-device + BYOB re-upload | $0 | **Best** | Caches only (purge risk) | Yes (local) | Yes | **Low** |
| D. Supabase/Firebase/S3 | **$$$ ongoing** | **Worst** (your servers, minors' data) | Yes | Yes | Cache-dep. | High (+legal) |

**Winner: A (CloudKit private DB)** as the sync backbone, with **C (BYOB)** retained as ingestion, and **KVS** as a complement for tiny settings. Reject D (violates "off my servers," creates COPPA/FERPA liability) except as ephemeral render scratch space for cloud TTS.

## 3. Recommended architecture

*Metadata + progress + bookmarks + chunked audio all live in the **user's CloudKit private database**; tvOS treats local `Caches` as a disposable re-downloadable mirror; BYOB upload remains the ingestion path; server-side TTS renders ephemerally and hands the package to the user's own iCloud.*

- **(a) Surviving the tvOS Caches purge.** CloudKit private DB is the source of truth, not `Caches`. On tvOS, `Caches/Readalong/Books` becomes a pure download cache of CKAssets (keep `ImportedBooks.booksDir` where it is — only what *backs* it changes). On launch, rebuild the library from CloudKit `Book`/`Chapter` records (always present); when a book opens, download its `AudioChunk` CKAssets if purged. Reading progress is never lost — it's a CloudKit record.
- **(b) Syncing across tvOS/iOS.** Both apps declare the same iCloud container (`iCloud.com.readalong`) → they share one private DB automatically (no accounts, no server). Use `NSPersistentCloudKitContainer` for `Book`/`Chapter`/`Progress`/`Bookmark`. On tvOS, treat audio CKAssets as on-demand (don't auto-download every book on launch — metadata only).
- **(c) Keeping audio off the developer's servers.** Audio is a CKAsset in the user's private DB — it never touches developer infrastructure. The developer's CloudKit *public* DB (the only billed thing) stays empty.
- **(d) Preserving BYOB.** The Wi-Fi `UploadServer` is unchanged; after `installFromStaging` validates, transcode WAV→AAC and write `Book`/`Chapter`/`AudioChunk` records to CloudKit. Users who never sign into iCloud still get fully local BYOB (graceful degradation). Add an "Export package" action so the library is never locked in.
- **(e) "Upload a book → cloud TTS" without retaining data.** Ephemeral render-and-forget: client uploads source *text* → server renders TTS → assembles `readalong.json` + AAC in a temp dir keyed to an opaque job id → returns a short-TTL signed download URL → the **client** downloads and writes it into the user's own CloudKit → server **deletes the temp render immediately**. No account, no library, no audio at rest; log only non-PII job metrics.

```
        USER'S iCLOUD (CloudKit private DB) — developer pays $0
   Book (metadata) · Chapter (inline timing) · Progress · Bookmark · AudioChunk (CKAsset ≤50MB)
                         │  CKSubscription / push-driven sync
              ┌──────────┴───────────┐
        tvOS app                 iOS app
   Caches = purgeable mirror   Caches/AppSupport
   (re-hydrates from iCloud)   (Documents OK)
              └──────────┬───────────┘
        BYOB ingestion (unchanged): Wi-Fi upload → transcode to AAC → write records
   Settings/prefs (font, speed, language): NSUbiquitousKeyValueStore (1 MB)
```

## 4. Sync data model

Keep syncing metadata tiny; treat audio as chunked CKAssets that re-download.

```
RecordType: Book          // ~1–3 KB; one per book
  id, title, author, model, voice, accentHex, schema
  cover: CKAsset?         // ≤5 MB, optional
  audioCodec: String      // "aac-64k-mono" | "wav" | "opus"
  totalDuration: Double
  source: String          // "byob" | "cloud-tts"  (provenance/TOS)

RecordType: Chapter       // ~2–20 KB inline timing; one per chapter
  bookRef: Reference(Book, .deleteSelf)
  index, title, start, duration
  segments: [Bytes]       // inline [{start,end,text}] JSON, gzipped (< 1 MB record cap)

RecordType: AudioChunk    // the ONLY large records; chunk ≤ 50 MB each
  bookRef, chapterIndex
  data: CKAsset           // AAC chunk, hardware-decoded, seekable

RecordType: Progress      // ~200 bytes; one per book per user
  bookRef, chapter, time, updatedAt, isLastOpened

RecordType: Bookmark      // ~300 bytes; one record PER bookmark
  bookRef, chapterIndex, time, label, createdAt
```

Design notes: **bookmarks are independent records, not an array on Book** → concurrent edits from two devices merge naturally. `Chapter.segments` is the existing inline v2 timeline, gzipped, under the 1 MB record limit (spill to a CKAsset only in the rare >1 MB case). **Settings go in `NSUbiquitousKeyValueStore`** (tiny, global, near-free):

```
"settings.font" : String        // e.g. "OpenDyslexic"
"settings.fontScale" : Double
"settings.language" : String     // en | es | zh
"settings.playbackRate" : Double
"settings.theme" : String
```

## 5. "Save stuff" concretely

| Thing to save | Where | How it syncs | Notes |
|---|---|---|---|
| Reading position (chapter + time) | CloudKit `Progress` (migrated from `ProgressStore`/UserDefaults) | Auto via push | Survives tvOS purge & reinstall; cross-device "continue listening." `updatedAt` resolves which device is ahead. |
| Bookmarks (timestamp + label) | CloudKit `Bookmark` records (one each) | Auto; merge-friendly | Powers timebar markers; add/delete from either device. |
| Custom covers | CloudKit `Book.cover` CKAsset (≤5 MB) | Auto | Lets users change artwork; follows them. |
| Font / speed / language / theme | `NSUbiquitousKeyValueStore` | Auto, ~free | Global prefs. |
| Library list | CloudKit `Book`/`Chapter` records | Auto | Tiny; always present even after a Caches purge. |
| Book audio | CloudKit `AudioChunk` CKAssets, mirrored to local `Caches` | **Lazy / on-demand** | Download when a book is opened; let tvOS purge; re-download next open. |

**What should NOT sync eagerly:** audio bytes on tvOS (keep Caches a lazy cache; download on open only); settings into CloudKit (they belong in KVS).

## 6. Risks & open questions

1. **iCloud free-tier (5 GB) exhaustion — the #1 real risk.** At AAC 64 kbps a book is ~150–470 MB → a free 5 GB account holds only **~10–30 audiobooks** (2–4 as WAV), and it's shared with Photos/Backup. Mitigations: AAC by default (non-negotiable); a per-book "store audio in iCloud" toggle (opt-out → audio stays local-only, metadata still syncs); a visible "this book uses ~XXX MB of your iCloud" indicator; document the $0.99/mo 50 GB tier. **School accounts are fine** — Managed Apple Accounts get 200 GB each (~400–1,300 AAC books).
2. **CKAsset size limit ambiguity (50 MB documented vs larger in practice).** Mitigated by chunking audio to ≤50 MB per CKAsset (chapter-sized). Validate on real Apple TV: download time/memory for several 40 MB chunks back-to-back; pre-fetch the next chapter's chunk while the current plays.
3. **tvOS CloudKit asset download size/time & offline.** Re-hydrating a purged book means downloading 150–470 MB over home Wi-Fi before playback — show determinate progress, cache aggressively, allow download-ahead. Offline: fall back to whatever's in `Caches`; keep a UserDefaults progress fallback so progress works offline and merges on reconnect.
4. **COPPA/FERPA for school accounts.** Strongly favorable: CloudKit private DB + Managed Apple Accounts means you collect no PII and run no server holding minors' data. Require the TOS/privacy policy; for cloud-TTS, restrict to public-domain/user-owned text and retain nothing server-side; if you add analytics, exclude under-13/managed accounts. Don't introduce Firebase/Supabase/your-own-accounts for minors.
5. **Migration from today's UserDefaults + Caches.** Progress: on first launch of the CloudKit build, read `bookProgress.v1`/`lastBookId.v1` from UserDefaults and upsert into CloudKit `Progress` records once (guard with a `migratedToCloudKit.v1` flag), then read CloudKit-first / UserDefaults-fallback. Existing imported books in `Caches/Readalong/Books`: enumerate `ImportedBooks.loadAll()`, transcode WAV→AAC, write records to CloudKit; local copy becomes a cache. Keep bundled books local (`Catalog.bundled`). Migration is additive — if iCloud is unavailable the app behaves exactly as today.
6. **Open questions before building:** confirm `NSPersistentCloudKitContainer` lazy-asset behavior on tvOS 26 (if it eagerly pulls all CKAssets, model `AudioChunk` outside Core Data and fetch via raw `CKFetchRecordsOperation`); decide chunking strategy (per-chapter CKAsset recommended — matches v2 `start`/`duration`); verify gapless/timing fidelity after AAC transcode (< 50 ms drift).

## Relevant code
- `Readalong/Readalong/Model/Stores.swift` — import / Caches logic (BYOB ingestion to retain)
- `Readalong/Readalong/Model/ProgressStore.swift` — UserDefaults progress → migrate to CloudKit
- `Readalong/Readalong/Model/Book.swift` — Book/Chapter/Segment model
- `Readalong/Readalong/Model/UploadServer.swift` — BYOB ingestion
- `.claude/skills/readalong-audiobook/references/package-format.md` — readalong/2 format
