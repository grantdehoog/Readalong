# Readalong QA + bug-fix pass

Adversarial review of the cloud-pipeline + tvOS feature burst. Goal: find real bugs,
document them, fix the confident ones without regressing the green build/tests.

## Baseline (before any change)

| Suite | Command | Result |
|---|---|---|
| tvOS build | `xcodebuild -project Readalong/Readalong.xcodeproj -scheme Readalong -destination 'generic/platform=tvOS Simulator' -configuration Debug build CODE_SIGNING_ALLOWED=NO -quiet` | **exit 0** |
| tvOS tests | `xcodebuild test -project … -destination 'platform=tvOS Simulator,name=Apple TV' …` | **exit 0** |
| Python tests | `.venv314/bin/python -m pytest -q` | **36 passed, 1 skipped** (live cloud test skipped) |

## Final (after fixes)

| Suite | Result |
|---|---|
| tvOS build | **exit 0** (green) |
| tvOS tests | **exit 0** — existing suite + **5 new** `AudioControllerSleepTests` |
| Python tests | **38 passed, 1 skipped** (+2 new cloud tests) |

## Findings by severity

| # | Sev | Area | File:line | Status |
|---|-----|------|-----------|--------|
| 1 | P2 | Cloud TTS error reporting | `src/readalong/cloud_tts.py` `synthesize` | **Fixed** (+2 tests) |
| 2 | P2 | Sleep timer UX (transport) | `Readalong/Readalong/Views/TransportBar.swift:129` `cycleSleep()` | **Fixed** (+5 model tests for sleep invariants) |
| 3 | P2 | Restore ↔ iCloud sync | `Model/BackupStore.swift:116` / `Model/CloudSync.swift` | Left — with reason |
| 4 | P2 | Backup coverage gaps | `Model/BackupStore.swift:30-34` | Left — with reason |
| 5 | P2 | `_canonicalize_wav` silent fallback | `src/readalong/cloud_tts.py:238` | Left — with reason |
| 6 | P2 | Cover override not live in Reader | `Views/ReaderView.swift` (CoverColumn) | Left — with reason |

### Verified-correct hotspots (probed, NO bug found)

These were specifically inspected for the suspected failure mode and proven sound, so the
report is explicit that they were checked rather than skipped:

- **OpenDyslexic font picker** — `UIAppFonts` *is* present in the merged `Info.plist`
  (verified against a clean build of the bundled app — `OpenDyslexic-Regular.otf` /
  `-Bold.otf`), the two `.otf` files *are* copied into the `.app` (the project is a
  `PBXFileSystemSynchronizedRootGroup`, so `Resources/Fonts/` is bundled automatically),
  and the embedded **PostScript names exactly match** the names `Typography.swift` uses
  (`OpenDyslexic-Regular` / `OpenDyslexic-Bold`, extracted from the OTF `name` tables).
  Weight→bold bucketing (`isBoldish`: semibold+) is sane; `Font.custom` degrades to system
  if a face is missing. **No bug.**
- **Sleep "end of chapter" core logic** — `advanceOrStop()` checks `sleepAtChapterEnd`
  *first* and pauses (no auto-advance) at the boundary; a NORMAL chapter end with sleep off
  still auto-advances; the flag is one-shot (cleared before `pause()` so the next chapter
  isn't silenced); the two modes are mutually exclusive (`setSleep`/`setSleepEndOfChapter`
  each clear the other). **No bug in the controller** — the only issue was in the *view's*
  cycle bookkeeping (finding #2).
- **iCloud sync launch race / re-entrancy** — `RootView.init` constructs `AudioController`
  (whose `init` runs `CloudSync.shared.start()` → *synchronous* `mergeFromCloud()`) **before**
  `ProgressStore.lastResume(in:)` is read, so the merge can't be clobbered by the resume read.
  Merge writes go straight to `UserDefaults` (not via `ProgressStore.save`/`BookmarkStore.add`),
  so they don't re-trigger the cloud push → **no change-notification write-back loop**.
  Bookmark merge is a union with the same ~1s tolerance `BookmarkStore` uses, deduping even
  near-duplicates that arrive within one remote payload. **No crash / no data-loss bug.**
- **Backup/Restore round-trip** — string/double/blob keys round-trip (base64 `Data` blobs,
  `iso8601` dates, version gating `env.version <= version`), missing keys tolerated on both
  export and restore, `restore` posts `.readalongDataRestored` which `AudioController`
  observes to reload bookmarks live. **Round-trip correct** (see finding #3 for the cross-
  device caveat, and #4 for which keys are intentionally out of scope).
- **Cover override** — a chosen palette re-skins the *generated* gradient cover and falls back
  to the true asset/imported image/own accents when cleared; the "Reset" swatch renders the
  book's TRUE artwork directly (not via `CoverView`) so an active override doesn't bleed into
  the preview; `LibraryView` observes `CoverStore.didChange` and redraws. **Correct** (see #6
  for the one place the live refresh isn't wired).
- **Localization** — `Localizable.xcstrings` is valid JSON (v1.0, source `en`), **every** one
  of the 70 strings has both `es` and `zh-Hans` translations (0 missing), `knownRegions`
  includes `es` and `zh-Hans`, and `ThemeManager.applyLanguage()` writes `["<lang>"]` to
  `AppleLanguages` for a specific language and **removes** the key for `.system`. **No bug.**
- **Cloud server `speed` contract** — `cloud_tts_server.py` accepts `speed` and records it in
  an `X-Speed-Ignored` response header **without** altering audio length (qwen3-tts-flash has
  no speed knob); clone-voice resolution wins over aliases and supplies the clone's VC model.
  `cloud_config` precedence (env var > file), missing-key error (key-free), and the key never
  being logged all hold. **No bug.**

---

## Detail

### 1 — P2 (Fixed): cloud TTS swallows DashScope "200-with-error-code" responses

**File:** `src/readalong/cloud_tts.py`, `CloudTtsClient.synthesize` /
`CloudTtsClient._post_with_retry`.

**What's wrong:** DashScope can return **HTTP 200** with a logical-error body
(`{"code": "...", "message": "..."}`, no audio) for content moderation, quota exhaustion,
or an invalid voice. The shared free-function `_post_json` (enrollment path) *did* check the
`code` field, but the TTS `synthesize` path did **not**. On such a response `synthesize`
fell through to `_extract_audio_url` (None) and `_extract_inline_audio` (None) and raised the
generic `"DashScope TTS response contained no audio url or data; keys seen: []"`, **masking
the real server message** and making failures hard to diagnose.

**Repro/reasoning:** Feed `synthesize` a 200 body `{"code": "Throttling.RateQuota",
"message": "quota exceeded"}`. Before the fix the raised message is the generic "no audio
url" string; the actual cause is lost. (Demonstrated network-free with a fake `requests`
session — see the new test.)

**Fix:** Extracted a shared `_raise_if_error(data)` helper (raises `DashScope error <code>:
<message>` only when `code` is truthy) and call it from **both** `synthesize` (right after the
POST) and `_post_json`. Surgical, key-free, no behavior change on success.

**Tests added** (`tests/test_cloud.py`):
- `test_raise_if_error_surfaces_logical_error` — the pure helper raises on a truthy code and
  is a no-op on a clean / empty-code body.
- `test_synthesize_surfaces_dashscope_error_code` — end-to-end through `synthesize` with a
  fake session; asserts the **real** message surfaces. Verified it **fails before** the fix
  (gets the generic "no audio url" message) and **passes after**.

### 2 — P2 (Fixed): transport sleep cycle desyncs after a one-shot sleep fires

**File:** `Readalong/Readalong/Views/TransportBar.swift:129`, `cycleSleep()`.

**What's wrong:** The sleep button cycled through `off → 5 → 10 → 15 → 30 → 45 → 60 →
endOfChapter → off` using a **local, free-running** `@State sleepIndex`. But the controller
clears sleep *on its own* when a minute timer expires (`sleepAt = nil`) or an end-of-chapter
pause fires (`sleepAtChapterEnd = false`) — both are one-shot. After either fires, the local
`sleepIndex` is stale, so the next press resumes from a *phantom* position: e.g. set "5 min",
the timer fires, then pressing sleep jumps straight to "10 min" (skipping 5), or after
end-of-chapter fires the next press lands on a stale step. The label/icon stayed correct
(they read live controller state), but the *cycle position* was wrong. Not a crash and not
data-loss — hence P2 — but a real, reproducible UX defect in a flagged hotspot.

**Fix:** Before advancing, if the controller reports nothing armed (`!c.isSleepArmed`), snap
`sleepIndex` back to `0` (off). The next press then always resumes the cycle at the first
timer rather than skipping ahead. Verified no regression to the normal cycle (between presses
within an active cycle `isSleepArmed` is true, so the index is untouched) and to the
deliberate cycle-to-off case.

**Tests added** (`Readalong/ReadalongTests/AudioControllerSleepTests.swift`, 5 cases):
the controller's sleep state machine — minute-timer arms (and is not end-of-chapter),
end-of-chapter arms (and has no countdown), the two modes are **mutually exclusive** (each
clears the other), `setSleep(minutes: nil)` clears, and `clearSleep()` clears both. These
guard the invariants the transport relies on. (The cycle bookkeeping itself is view state;
the model invariants it depends on are now covered.)

### 3 — P2 (Left, with reason): Restore doesn't re-seed iCloud; a later merge could overwrite it

**Files:** `Model/BackupStore.swift:116` `restore`, `Model/CloudSync.swift`.

`restore` writes the restored blobs straight into `UserDefaults` and posts
`.readalongDataRestored`, but it never calls `CloudSync.pushAll()` / re-stamps the restored
progress. With iCloud **active**, a subsequent `mergeFromCloud` (on the next external change
or relaunch) compares the restored local progress — which carries no fresh cloud timestamp —
against remote stamps and, under last-write-wins, **could overwrite the just-restored
position** with stale remote data. (Bookmarks are a union, so they're safe; only the LWW
progress is at risk.)

**Why left:** (a) iCloud is an unshipped *foundation* (no entitlement yet) — with iCloud off,
`CloudSync` is an inert no-op and restore behaves exactly as intended. (b) The Restore UI
already tells the user "your resume position … finishes applying the next time you open
Readalong," so the contract is honest. (c) A correct fix means re-stamping restored records
and force-pushing them as the newest write, which changes the sync conflict design — out of
scope for a surgical QA pass and risky to land without device testing. Documented for the
team to address when iCloud ships.

### 4 — P2 (Left, with reason): Backup omits `appLanguage` and `coverOverrides.v1`

**File:** `Model/BackupStore.swift:30-34`.

The backup envelope covers `lastBookId.v1`, `themeMode`, `readingFont`, `fontScale`,
`bookProgress.v1`, `bookmarks.v1`. It does **not** include `appLanguage` (UI-language
override) or `coverOverrides.v1` (per-book cover re-skins). A restore therefore won't carry
those two preferences across a wipe/reinstall.

**Why left:** This is a coverage choice, not a malfunction — and adding keys to the envelope
without bumping the format is a backward-compat decision (older app versions would ignore new
keys, which is fine, but it's a product call about what "backup" promises). Both are low-stakes
appearance preferences. Flagged so the team can decide; trivial to add later
(`stringKeys += ["appLanguage"]`, `blobKeys += ["coverOverrides.v1"]`).

### 5 — P2 (Left, with reason): `_canonicalize_wav` returns bogus-header bytes if `soundfile` is missing

**File:** `src/readalong/cloud_tts.py:238`.

If `soundfile` can't be imported, `_canonicalize_wav` returns the raw DashScope bytes
unchanged — which still carry the sentinel ~2 GB RIFF/`data` sizes — so the stdlib `wave`
module downstream reports a ~12-hour duration and concatenation breaks.

**Why left:** `soundfile` is a **declared dependency** (`pyproject.toml`), so this branch is
`# pragma: no cover` and can't trigger in a correctly-installed env; the existing
`test_canonicalize_wav_fixes_bogus_header` proves the real path is correct. Crashing would be
worse than degrading, so the fallback is defensible. Not worth adding a hard failure.

### 6 — P2 (Left, with reason): cover re-skin isn't live in the Reader's cover column

**File:** `Views/ReaderView.swift` (`CoverColumn`/`CoverView`).

`LibraryView` observes `CoverStore.didChange` and redraws its cards, but the Reader's
`CoverColumn` does not, so a re-skin chosen elsewhere wouldn't live-update the in-reader cover
until that view is rebuilt for another reason.

**Why left:** The "Change Artwork" sheet is launched from the **Library** (long-press a card),
which *is* wired to refresh; the reader cover updates the next time the reader is built (e.g.
on reopen). No incorrect state is shown — only a missed live refresh in a path that isn't the
entry point. Cosmetic; noted for completeness.

---

## Constraints honored

- **API key never printed or committed.** No edits to `secrets/`; `.gitignore` left intact
  (it already ignores `secrets/`, `*.env`, `*apiKey*`). No live API calls were made (the
  guarded `RUN_CLOUD_TESTS=1` smoke test stayed skipped); the new cloud test uses a fake
  in-process session, so it spends nothing.
- **Tree ends green** on tvOS build, tvOS tests, and Python tests.
- Fixes are minimal and match surrounding style; no sweeping refactors; speculative non-bugs
  were recorded as P2 rather than "fixed."

---

## Post-QA orchestrator fixes

**Finding #4 — now FIXED.** `BackupStore` now includes the two settings it was missing, so a
backup/restore is faithful:
- `appLanguage` added to `stringKeys` and `coverOverrides.v1` added to `blobKeys`
  (`Model/BackupStore.swift`) — interface language and per-book cover re-skins round-trip.
- `restore(from:)` now also mirrors `ThemeManager.applyLanguage`'s rule for the system
  `AppleLanguages` override (set for a specific language, cleared for system), so a restored
  device relaunches in the backed-up language instead of only showing the right picker state.

Re-verified after this change: tvOS build exit 0, tvOS tests 46 passed / 0 failures, Python
38 passed / 1 skipped.

---

# Round 2

Second adversarial QA pass over the large round-2 feature wave (player long-press pickers +
interruptible intro hold, Library sort/reorder/per-book bookmarks/custom covers, Settings
select-rows + storage bar + iCloud backup, the whole **Create** tab — Swift DashScope client,
book generation, voice cloning — and the 11-language live localization switch). Build was GREEN
at the start of this pass.

## Baseline (round 2, before any change)

| Suite | Command | Result |
|---|---|---|
| tvOS build | `xcodebuild -project Readalong/Readalong.xcodeproj -scheme Readalong -destination 'generic/platform=tvOS Simulator' -configuration Debug build CODE_SIGNING_ALLOWED=NO -quiet` | **exit 0** |
| tvOS tests | `xcodebuild test -project … -destination 'platform=tvOS Simulator,name=Apple TV' …` | **exit 0** (46 passed) |
| Python tests | `.venv314/bin/python -m pytest -q` | **55 passed, 1 skipped** |

## Findings by severity (round 2)

| # | Sev | Area | File:line | Status |
|---|-----|------|-----------|--------|
| R2-1 | **P0** | Per-book bookmark "open at bookmark" permanently clobbers the book's real resume position | `Views/LibraryView.swift:56` (seed) → `ReadalongApp.swift:85-87` (re-save) | **Fixed** (+ wiring; invariant test on prefs/backup) |
| R2-2 | **P1** | `AVAudioSession` never re-activated after an interruption (Siri/alarm) — audio can stay dead | `Audio/AudioController.swift:579-585` (+ no interruption observer anywhere) | **Fixed** |
| R2-3 | **P1** | Narration speed + skip intervals not persisted — the new long-press pickers' values reset every launch; also absent from backup | `Audio/AudioController.swift:13-15, 315-323, 359-364`; `Model/BackupStore.swift:33` | **Fixed** (+3 store tests, +1 backup round-trip test) |
| R2-4 | **P2→fixed** | Two main-screen header subtitles built by String interpolation don't localize / don't switch live | `Views/ChapterListView.swift:43`, `Views/BookmarksView.swift:45` | **Fixed** (cheap) |
| R2-5 | **P1 (needs on-device verify)** | `highPriorityGesture(LongPressGesture)` on focusable buttons is the known-unreliable tvOS dual-action pattern (tap-vs-hold) for all 4 new long-press features | `Views/TransportBar.swift:84/91/125`, `Views/ReaderView.swift:178/322` | **Left** — see reasoning |
| R2-6 | P2 | `.id(theme.languageToken)` on the root `TabView` rebuilds the whole tree on a language change — loses scroll/sheet/per-screen state (audio survives) | `ReadalongApp.swift:76` | **Left** — deliberate design tradeoff |
| R2-7 | P2 | Recency (`.recent` sort) not recorded on deep-link launch or resume-on-launch paths | `Views/LibraryView.swift:29` (only write site) vs `ReadalongApp.swift:27/29` | **Left** — minor sort inaccuracy |
| R2-8 | P2 | Swift `DashScopeClient.synthesize` omits the Python `_canonicalize_wav` step | `Create/DashScopeClient.swift:106-110` | **Left** — mitigated by `WAVTool` (see reasoning) |
| R2-9 | P2 | Settings skip-back option set `[10,15,30]` differs from the transport picker `[10,15,30,45,60]`; a 45/60s pick shows no selected row in Settings | `Views/SettingsView.swift` vs `Audio/AudioController.swift:310` | **Left** — cosmetic selection state |
| R2-10 | P2 | `estimateBook` uses `text.count` (grapheme clusters) vs Python `len(text)` (code points); diverges only for emoji/combining chars | `Create/CostEstimator.swift:91` | **Left** — negligible edge case |

### Fixed — detail

**R2-1 (P0, data loss) — bookmark preview erased the user's reading position.**
Tapping a per-book bookmark called `ProgressStore.save(bookId:chapter:time:)` to *seed* the resume
point so the existing open path would land there. But `bookProgress.v1` holds exactly one `Entry`
per book, so that overwrote where the user actually was — and `ReadalongApp.open` then called
`controller.saveProgress()`, locking the bookmark position in even if they never pressed play.
Re-opening the book (or resume-on-launch) then resumed at the previewed bookmark; the genuine
position was gone with no recovery.
*Fix:* thread the bookmark target through the open path instead of laundering it through the shared
progress entry. `LibraryView.open` is now `(Book, resumeAt:(chapter,time)?) -> Void`; the bookmarks
sheet passes the target directly (`openTracking(book, resumeAt:)`), and `ReadalongApp.open(_:resumeAt:)`
loads at that spot **without** calling `saveProgress()`, leaving `bookProgress.v1` untouched until the
user actually listens past it. The Continue panel / book cards use a `(Book)->Void` adapter (`openBook`)
so their behavior is unchanged. (Files: `Views/LibraryView.swift`, `ReadalongApp.swift`.)

**R2-2 (P1) — audio dies after an interruption.**
The latency refactor activates `AVAudioSession` once (guarded by `sessionActivated`) instead of
per chapter-load. That removed the only thing that was (incidentally) re-activating the session
after a Siri/alarm interruption — and there is **no `AVAudioSession.interruptionNotification`
observer anywhere** (verified by grep: zero matches across the app). After an interruption tvOS
deactivates the session; nothing re-activated it, so the next `play()` could silently fail.
*Fix:* register an `interruptionNotification` observer in `AudioController.init`. On `.began` it
mirrors a normal `pause()`; on `.ended` it re-activates the session with `setActive(true)` and
resumes only when the system's options include `.shouldResume` and we were playing. Hops to the
main actor; uses `[weak self]`. (File: `Audio/AudioController.swift`.)

**R2-3 (P1) — speed + skip intervals didn't survive relaunch (and weren't backed up).**
`rate`/`skipBack`/`skipForward` were plain in-memory vars; the setters never wrote `UserDefaults`
(the doc comment even admitted "not persisted today"). So the whole point of the new long-press
speed/skip pickers — tuning these — was lost on every launch, and they were also missing from the
backup payload.
*Fix:* new `PlaybackPrefsStore` (matches the other `enum`+`static var defaults` stores) persists the
three values; `AudioController.init` restores them (clamping the rate into range) and the three
setters write through it. Added `playbackRate.v1`/`skipBack.v1`/`skipForward.v1` to
`BackupStore.doubleKeys`, so a Restore brings the listening setup back too. (Files:
`Model/ProgressStore.swift`, `Audio/AudioController.swift`, `Model/BackupStore.swift`.)
*Tests:* `PlaybackPrefsStoreTests` (defaults / rate / skip round-trips) and
`BackupStorePlaybackPrefsTests` (export → wipe → restore brings the prefs back) in
`ReadalongTests/ProgressStoreTests.swift`. Both fail before the fix (no persistence / not in the
backup key set) and pass after.

**R2-4 (P2, cheap) — two headers wouldn't localize / live-switch.**
`Text("\($0.chapters.count) chapters in “\($0.title)”")` and `Text("Saved spots in “\($0.title)”")`
pass an *interpolated Swift String* to `Text`, which bypasses `LocalizedStringKey` — always English,
never re-resolves on a language change.
*Fix:* wrap in `String(localized:)` (with interpolation) so they localize and switch live; the
literal fallbacks were already localized. (Files: `Views/ChapterListView.swift:43`,
`Views/BookmarksView.swift:45`.)

### Left unfixed — reasoning

**R2-5 (P1, needs on-device verification) — tvOS long-press gesture conflict.**
All four new long-press features attach `highPriorityGesture(LongPressGesture(...))` to focusable
buttons (speed/skip pills, chapter pill, focus-mode line). On tvOS the Siri-Remote Select is a
button press, not a touch in the gesture's coordinate space, and a *high-priority* long-press can
race the Button's primary action — the classic outcome is either the short Select being swallowed
or the long-press never firing. **This is a genuine risk**, but it can only be confirmed (and a
correct alternative chosen between `simultaneousGesture`, focus-state-driven detection, or a
`.contextMenu`) by running on a real Apple TV / the gesture harness — which isn't available here.
"Fixing" it blind would risk regressing the currently-green build and the headline feature of the
wave. Recorded as P1 pending on-device verification rather than guessed at. (Files:
`Views/TransportBar.swift:84/91/125`, `Views/ReaderView.swift:178/322`.)

**R2-6 (P2) — `.id(languageToken)` rebuilds the whole tree.** Re-keying the root `TabView` on the
language token discards every child `@State` (scroll position, open sheets, per-screen state) on a
language change; the selected tab and audio survive (both owned above the `.id`). This is an
intentional tradeoff the author made to force `LocalizedStringKey` re-resolution; narrowing the
refresh boundary is a real improvement but an architectural change with regression risk, out of
scope for a confident minimal fix. Recorded for follow-up.

**R2-7 (P2) — recency not stamped on launch paths.** `RecencyStore.record` is only called from
`LibraryView.openTracking`, so a book opened via deep-link or resume-on-launch isn't stamped and can
sort to the bottom of `.recent`. Functional inaccuracy of one sort mode, not a crash; the in-library
open paths (the common case) are correct. Left as a minor polish item.

**R2-8 (P2) — missing `_canonicalize_wav` in the Swift client.** Python re-encodes the downloaded WAV
because DashScope's streamed result can carry a sentinel ~2GB `data`/RIFF size that the stdlib `wave`
module trusts (→ ~12h durations, broken concat). In Swift this is **already mitigated**: the book
pipeline never trusts the header — `WAVTool.parse` clamps the `data` chunk to
`min(declared, bytesRemaining)` and `concatenate` re-writes a fresh, correct header from the actual
PCM length, and `realDurationSeconds` measures from decoded frames (all covered by `BookGenTests`).
The only residual gap is an exotic clip that puts trailing non-audio chunks *after* an oversized
`data` chunk, where the byte-clamp would over-read them as PCM (soundfile would not) — unobserved in
practice. Recorded as a latent P2; not worth a fix that would duplicate WAV re-encoding on-device.

**R2-9 / R2-10 (P2)** — cosmetic skip-list mismatch in Settings, and a grapheme-vs-codepoint count
difference in `estimateBook` that only matters for emoji/combining characters. Both negligible.

### Verified-correct hotspots (probed in round 2, NO bug found)

Inspected for the specific suspected failure mode and proven sound:

- **DashScope client vs Python** — request/response shapes match: endpoint paths
  (`…/multimodal-generation/generation`, `…/tts/customization`), body keys
  (`input.text`/`voice`/`language_type`; enrollment `action`/`target_model`/`preferred_name`/
  `audio.data` as a base64 data URI), the **HTTP-200-with-error-`code`** handling (`raiseIfError`
  mirrors `_raise_if_error`, incl. non-string codes), and the presigned `output.audio.url` download
  with **no bearer header** (matches `_download`). Retry/backoff (429/5xx, `Retry-After`) matches.
  (`Create/DashScopeClient.swift`.)
- **Cost math** — `CostEstimator` is an exact port of `pricing.py`: per-char TTS, separate
  input/output LLM token rates, the 20% markup, the chars/token + output-ratio heuristics — all
  identical, already covered by `CreateTests`.
- **Book generation** — `WAVTool` measures real duration from frames (not the header) and writes a
  correct combined header; cumulative chapter-relative segments are correct; the v1 package decodes
  via `ImportedBooks.loadAll()` / `SyncLoader`; regenerate rewrites only the targeted chapter and
  preserves siblings by reading them back; cancel restores prior status without corrupting the
  package; the manifest is written last (crash-safe). All in `BookGenTests`.
- **Library** — sort persists and falls back to `.alpha`; reorder switches to `.custom` and
  persists; `BookOrderStore.apply` appends new books (never filters them out) and ignores deleted
  ids; reorder array ops are bounds-checked; cover precedence is image > palette > artwork >
  generated with a `fileExists` guard (deleted image falls through, no crash); Wi-Fi cover upload
  validates type + size + a real `UIImage(data:)` decode and strips path traversal (regression-tested).
- **Settings / iCloud** — `SelectRow` bindings round-trip to the same source; the storage capacity
  bar guards `total > 0` everywhere (no divide-by-zero / NaN, handles unavailable values, uses the
  tvOS-appropriate `.volumeAvailableCapacityKey`); bookmark delete reloads the list; `writeBackupFile`
  falls back from the ubiquity container to local Caches safely (nil → no crash) and runs off the main
  actor; `restore` writes synchronously then `reseedFromLocal` (correct order, no clobber); sheets
  provide `.onExitCommand`/focus sections (no focus traps).
- **Localization** — the `Bundle.main` swizzle installs in `ThemeManager.init` (before first render);
  a missing `.lproj` degrades to the base language with no force-unwrap; "System" restores the device
  language (transparent pass-through + clears `AppleLanguages`); no retain cycle in the language store.
- **Player** — speed/skip clamping admits no 0/negative/absurd values; disabled chevrons are both
  `.disabled` and guarded by `hasPrev/NextChapter` + `indices.contains` (no index-out-of-range at
  first/last chapter); `toggleBookmarkAtLine` is index-safe and idempotent; `activeSegmentFraction`
  divide-by-zero is precluded by `SyncSegment.duration`'s `max(0.0001,…)` clamp; remote-command and
  volume observers are registered once.

## Final (round 2, after fixes)

| Suite | Result |
|---|---|
| tvOS build | **exit 0** (green) |
| tvOS tests | **exit 0** — 86 executed, 1 skipped (Keychain-in-simulator), 0 failures; includes **4 new** (3 `PlaybackPrefsStoreTests` + 1 `BackupStorePlaybackPrefsTests`) |
| Python tests | **55 passed, 1 skipped** (unchanged — no Python changed this pass) |

- No live cloud API calls were made (no key present; the DashScope client was reviewed by code
  comparison to the proven Python only). API-key files stay untracked and gitignored
  (`*apiKey*`, `secrets/`); `.gitignore` was not weakened.
- Fixes are minimal and style-matching; the one P0 and three P1/P2s fixed are the ones with high
  confidence; speculative or device-only items recorded as P1/P2 rather than guessed at.
- Tree ends green on all three suites.
