# Bug Audit & Hardening Report — Pass 2 (deeper)

**Date:** 2026-06-20
**Scope:** A second, deeper bug-hunting pass targeting the surface pass 1 under-covered — the pure-UI SwiftUI views, audio/transport edge cases, the book-creation flow, the `scripts/` entry points, the *real* sampler frontend (`static/app.js`), and concurrency in the stores and the sampler server.
**Method:** 6 parallel subagents on non-overlapping ownership zones (built on top of pass 1; prior fixes preserved). The orchestrator then compiled + ran **both** full suites on the tvOS 26.5 simulator and `.venv314` and fixed every test that didn't hold up at runtime.

> Pass 1 is documented in [BUG_AUDIT_REPORT.md](BUG_AUDIT_REPORT.md) (24 bugs, ~248 tests).

## Result at a glance

| | After pass 1 | After pass 2 |
|---|---|---|
| Python tests | 216 passed, 1 skipped | **285 passed, 1 skipped** (+69) |
| Swift tests (tvOS 26.5 sim) | 278 passed | **387 run, 0 failures, 6 skipped** (+109) |
| Bugs fixed this pass | — | **21** |
| **Combined bugs fixed (both passes)** | — | **45** |
| **Combined tests** | — | **672** (285 Python + 387 Swift) |

Both suites are fully green with every pass-1 + pass-2 change applied together.

---

## Bugs found & fixed this pass (21)

### Crashes / data integrity
| Sev | Area | Bug | Fix |
|---|---|---|---|
| HIGH | `Model/LibraryOrderStore.swift` | `apply()` did `Dictionary(uniqueKeysWithValues:)` over the stored order — a **duplicate id** in the persisted/corrupt blob **traps**, crashing the *entire* library view on every render. | Build the rank map with `uniquingKeysWith:` (earliest rank wins) — duplicate-tolerant, never traps. |
| HIGH | `sampler/server.py` | Unsynchronized read-modify-write of `voices.json` across `ThreadingHTTPServer` threads → **lost updates**; non-atomic write → readers could see a **truncated file** (library transiently looks empty). | A re-entrant lock around each load→mutate→write, and atomic `write` (tmp + `os.replace`). |
| MEDIUM | `Theme/Theme.swift` | `formatTime` did `Int(seconds)` after only an `.isFinite` check — a **finite-but-huge** `duration` from a corrupt/malicious `readalong.json` (no upper clamp on import) **traps** and crashes the chapter list / bookmark sheet. | Clamp to `Int32.max` (~68 y) before the conversion. |
| HIGH | `Audio/AudioController.swift` | `seekForward` clamped the target to `duration` then snapped to the last line — so skip-forward near a chapter end **bounced to the last line instead of advancing**, and from inside the last line it could move **backward**. | Cross into the next chapter (or pin to end on the last); in-chapter skips still snap to the line. |

### Concurrency / lifecycle / resource leaks
| Sev | Area | Bug | Fix |
|---|---|---|---|
| MEDIUM | `sampler/server.py` | `spawn_inference_server` was an unguarded check-and-act on `_infer_proc` → two concurrent first-hits **fork duplicate MLX servers**. | Serialize the check-and-spawn under a lock. |
| MEDIUM | `sampler/static/app.js` | "Record again" re-entered `beginRecording` without teardown → leaked the prior **object URL, mic stream, AudioContext, and timer** every take. | Idempotent `teardownRecording()` called on (re)start and reset. |
| LOW | `Create/HoldToConfirmButton.swift` | The hold-completion `DispatchWorkItem` could still fire after an early release (`cancel()` is a no-op once executing) → spend triggered after the user let go. | `guard holding` in `fireCompleted` (release clears it first). |

### Bad input / robustness (crash-to-clean-error)
| Sev | Area | Bug | Fix |
|---|---|---|---|
| MEDIUM | `src/readalong/tts.py` | `OpenAiSpeechBackend`/`MlxServerBackend` wrote an HTTP-200 body straight to a `.wav` after only a status check — a JSON/HTML error body became an unplayable garbage file. | `_ensure_wav_bytes()` (RIFF/WAVE magic) gate; key-free error, writes nothing on mismatch. |
| MEDIUM | `scripts/cloud_tts_server.py` | Request-supplied `voice`/`speed` echoed into response headers unsanitized → **CRLF header injection / response splitting**, and a non-latin-1 voice id raised `UnicodeEncodeError`. | `_header_safe()` strips control chars + coerces to latin-1. |
| LOW | `scripts/*` | `load_voice_map` entries used `entry["voice_id"]` → `KeyError` (a 500 + traceback in the server) on a hand-edited registry. | `.get("voice_id")` with graceful fallthrough. |
| LOW | `scripts/render_book.py` | `int(sys.argv[1])` raised a bare traceback on bad input. | `parse_range()` → clean `SystemExit` + inverted-range guard. |
| LOW | `scripts/cloud_verify.py` | `data["choices"][0]["message"]` raised on a malformed 200 in a tool whose job is to report cleanly. | try/except → clean "unexpected response shape". |
| LOW | `sampler/server.py` | `x["id"]` / `v["clip"]` lookups → `KeyError` turned an unrelated request into a 400/500. | `.get()` lookups; clip-less voice rejected cleanly. |

### Security
| Sev | Area | Bug | Fix |
|---|---|---|---|
| MEDIUM | `Create/Keychain.swift` | `set` returned `false` (dropping the write) when `SecItemAdd` hit `errSecDuplicateItem` (delete raced) → a credential silently not saved. | Fall back to `SecItemUpdate` so the value lands. |
| LOW | `sampler/server.py` | Voice **delete unlinked whatever `clip` held** — a corrupt `voices.json` with `"clip":"../.."` could delete files outside the library dir. | `unlink` only when `is_relative_to(VL_LIB)`. |

### Smaller correctness / UX
| Sev | Area | Bug | Fix |
|---|---|---|---|
| MEDIUM | `Create/CreateBookSheet.swift` | Title/Author auto-fill was gated by a once-flag, so sending a *different* source file before continuing kept the **first file's** metadata. | Reset prefill state + clear fields on each parse. |
| MEDIUM | `Audio/AudioController.swift` | Bookmark "here" tolerance (1.0 s) vs next/prev threshold (0.6 s) overlapped — a bookmark could be both "current" and the offered "next". | Unify on one `bookmarkHereTolerance`. |
| LOW | `Audio/AudioController.swift` | A corrupt `playbackRate.v1` (`NaN`) survived the `min/max` clamp (neutralized to 0.5 only by argument-order luck). | Explicit `isFinite ? r : 1.0`. |
| LOW | `Views/TransportBar.swift`, `SkipIntervalPicker.swift` | `"gobackward.\(N)"` produced a non-existent SF Symbol (blank button) for any unsupported interval. | `skipGlyph()` falls back to the base symbol. |
| LOW | `sampler/static/app.js` | A throw in `initCreate()`/`wireNarrate()` became a silent unhandled rejection (app half-initialized, no feedback). | Top-level `init().catch` surfaces the error. |

All 5 pass-1 "suspected, not changed" audio items (Agent 2) were re-evaluated and **confirmed real + fixed**.

---

## Tests added this pass (~178)

- **Swift (+109)** — 6 new `Audit2_*` files: transport/audio edges (seek-cross-chapter, cycleSpeed, bookmark bands, NaN/skip-glyph), generation engine (full pipeline via an in-process fake TTS engine: ordering, cost, cancel, fail-fast, re-entrancy), persistence/Keychain/package, reader/library/`formatTime`/`Color(hex:)`, and ThemeManager/fonts/languages.
- **Python (+69)** — new `test_scripts.py`, `test_model_registry.py`, `test_prompts.py` + expansions to `test_tts/pricing/cloud_voices/presets_profiles/sampler`: WAV-magic guards, header sanitization, arg parsing, registry integrity, prompt-placeholder contracts, and the sampler's concurrency/atomicity/path-safety.

## Verification gaps the build+run caught (and I fixed)
The Swift agents wrote tests *without compiling* (full tvOS builds are slow). Running them surfaced **19 test-only failures** that I corrected — all were wrong test assumptions, not product bugs:
1. **Chunk-count assumption** — a helper assumed five short paragraphs = five chunks, but `paragraphChunks` packs under the 4500-char cap → 1 chunk. Sized the paragraphs to be one-per-chunk + added a sanity assertion.
2. **Retry vs. terminal error** — the "terminal failure" test threw a generic error, which the generator *retries* (and the retry succeeded). Switched the fake to a terminal `DashScopeError` (fail-fast, no 14 s backoff).
3. **Keychain in an unsigned test host** — round-trip `SecItem*` tests can't pass without a keychain entitlement; made them **skip** when unavailable (still run on a signed device).
4. **`AppleLanguages` nil** — clearing the per-app override falls back to the OS device language (the key is never nil in `UserDefaults.standard`); assert the override is gone instead.

## Notable items flagged but deliberately NOT changed
- **`DesignVoiceSheet` base-voice/instruct mismatch** — real, but the sheet is dead code (removed from the UI); fixing dead UI is churn.
- **Sampler destructive routes remain unauthenticated** (localhost-only) — input validation hardened; auth is a design decision out of scope for a bug-fix pass.
- **Settings skip-interval option lists** are a curated subset of the transport's (display em-dash, no crash) — left as intentional.
- **`CloudSync` union-only bookmark merge** — by-design non-destructive cross-device tradeoff (a tombstone is a risky data-model change).
