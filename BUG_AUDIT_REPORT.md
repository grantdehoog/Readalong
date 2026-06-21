# Bug Audit & Hardening Report

**Date:** 2026-06-20
**Scope:** Full Readalong codebase — tvOS SwiftUI app, Python CLI (`src/readalong`), helper `scripts/`, and the web `sampler` + `prototype`.
**Method:** 6 parallel subagents, each owning a non-overlapping set of files (no concurrent edits to the same file), each finding + fixing real bugs and writing regression tests. The orchestrator then compiled and ran *both* full test suites to verify the changes hold together.

## Result at a glance

| | Before | After |
|---|---|---|
| Python tests (`.venv314` pytest) | 55 passed, 1 skipped | **216 passed, 1 skipped** (+161) |
| Swift tests (tvOS 26.5 sim, XCTest) | — | **278 passed, 2 skipped, 0 failures** |
| Bugs fixed | — | **24** |
| New tests added | — | **~248** (161 Python + ~87 Swift across 7 new `Audit_*` files) |
| Files changed | — | 16 source + 6 test files; **no file touched by two agents** |

Both suites are fully green with all fixes applied together.

---

## Bugs found & fixed (24)

### Security / data-integrity
| Sev | Area | Bug | Fix |
|---|---|---|---|
| HIGH | `UploadServer.swift` | Path traversal: a filename decoding to `.`/`..` (or containing NUL) escaped the staging sandbox via `appendingPathComponent("..")`. | `safeFileName()` strips NUL and rejects dot-only names → 400. |
| MED | `UploadServer.swift` | A client sending **more** bytes than its `Content-Length` had the overflow appended to the staged file (corrupting a `sync.json`/CSV). | Trim each write to the advertised length; complete and ignore the rest. |
| MED | `cloud_config.py` | DashScope **API key leaked in the dataclass `repr`** — any `print(cfg)`/log/traceback would expose the secret. | `field(repr=False)` redacts the key while keeping it usable. |
| MED | `sampler/server.py` | Unbounded request-body read (`rfile.read(Content-Length)`) — memory-exhaustion DoS; malformed length raised. | 64 MiB cap (`MAX_BODY_BYTES`) + `413`; malformed length → 0. |
| MED | `sampler/server.py` | Bad query/JSON params raised `ValueError`/`KeyError` → raw 500 with **stack trace leaked** to the client and half-written responses. | `_guard` wrapper maps bad input→400, oversize→413, else→generic 500 (trace to stderr only). |
| LOW | `sampler/server.py` | Path-traversal check asymmetric (`fname` checked, `job` not) on the audio route. | Check `..` on both params (defense-in-depth alongside the existing `resolve()` guard). |
| MED | `Stores.swift` | Remote-import cover written to disk with **no size limit** (the staging path enforced 5 MB; the URL path didn't). | Enforce `maxCoverBytes` on the downloaded cover; clean up + reject on overflow. |

### Correctness — audio & timeline (the core read-along promise)
| Sev | Area | Bug | Fix |
|---|---|---|---|
| HIGH | `WAVConcatenator.swift` | Concatenating a segment whose payload wasn't a whole number of frames **byte-shifted every following segment** → the rest of the chapter decoded as noise. | Append only `frameCount × blockAlign` bytes, dropping stray partial-frame bytes. |
| HIGH | `package.py` | Chapter `start` offsets / manifest `duration` came from `sync.json`'s rounded per-segment sums, not the real WAV → **cumulative chapter de-sync** in the app. | Use `wav_duration()` of the actual audio for each chapter offset/duration. |
| HIGH | `package.py` | Chapter folders sorted **lexicographically** (`ch1, ch10, ch2 …`) → audiobook played out of order. | Numeric sort key on the embedded chapter number. |
| HIGH | `AudioController.swift` | An audio-session interruption (Siri/call/alarm) **auto-resumed playback even if the user had paused** before it. | Gate `.ended` resume on a `wasPlayingBeforeInterruption` flag. |
| MED | `AudioController.swift` | A seek/scrub/bookmark-jump during the ~0.8 s chapter intro left the transport showing "playing" while the clock was frozen. | Resume the player after clearing the intro when still meant to be playing. |

### Correctness — networking, generation, CLI
| Sev | Area | Bug | Fix |
|---|---|---|---|
| MED | `DashScopeClient.swift` | Inline base64 audio with embedded newlines/whitespace failed Swift's strict decoder → false "empty audio" error. | Decode with `.ignoreUnknownCharacters` (matches Python's tolerance). |
| MED | `DashScopeClient.swift` / `TTSEngine.swift` | A user **cancel** mid-chunk was caught as a generic network error and **retried** instead of stopping. | Re-throw `CancellationError` before the retryable catch. |
| MED | `cloud_tts.py` | `_canonicalize_wav` raised an opaque `LibsndfileError` when a presigned download returned a non-audio body (HTML error page). | Wrap decode; raise a clean `RuntimeError` with byte/head context. |
| MED | `llm.py` | OpenAI/Ollama response parsers leaked `'str' object has no attribute 'get'` on a non-dict `message`. | Add `AttributeError` to the handled-exception tuple. |
| MED | `cli.py` | `sample` with all-whitespace `--voices` died with a cryptic `FileNotFoundError`. | Validate voices up front (clear `ValueError`); ensure out dir exists. |
| MED | `prototype/app.js` | Importing a malformed `sync.json` threw an unhandled rejection, silently no-op'd, and **leaked blob URLs**. | Wrap parse/validate in try/catch; alert + bail before minting object URLs. |
| MED | `prototype/app.js` | `loadBook` mutated app state **before** a fallible fetch → a 404/bad-sync left the reader pointing at a never-loaded book. | Fetch + validate first; mutate state only on success. |

### Lower severity
| Sev | Area | Bug | Fix |
|---|---|---|---|
| LOW | `cloud_tts.py` | Retry slept even after the **final** attempt (≈6 s of dead time before the inevitable raise). | Gate the connection-error sleep on `attempt < max_retries-1`. |
| LOW | `audio.py` | `analyze_wav` reported leading/trailing silence **longer than the clip** (final window over-counted). | Clamp each run's end to the real duration. |
| LOW | `sampler/server.py` | `extract_excerpt` did unsafe slice math on a negative/huge `max_chars`. | Clamp to `1…100 000`. |
| LOW | `prototype/app.js` | `coverUrl` interpolated into `innerHTML` unescaped (attribute injection). | `escapeHtml` the cover URL. |
| LOW | `BackupStore.swift` | Restored cover-palette overrides didn't refresh until app relaunch. | Post `CoverStore.didChange` after restore. |

---

## Tests added

- **Python (+161):** `test_sync.py`, `test_package.py`, `test_presets_profiles.py`, `test_llm.py`, `test_cloud_config.py`, `test_cloud_voices.py`, `test_sampler.py` (new) + expansions to `test_chunking/audio/textio/cli/cloud/pricing`. Cover WAV-header math, chapter ordering & timeline-tracking, retry/cancellation, key-redaction, path-sanitization, body-size caps, and LLM-response parsing.
- **Swift (~87 across 7 new `Audit_*` files + `UploadServerTests`):** time→line-index sync mapping, seek/clamp, interruption resume, WAV frame-alignment & header round-trips, chunking boundaries, cost math, Keychain CSV parsing, library-order stability, and an end-to-end **raw-socket** upload test that actually exercises the `Content-Length`-overflow trim.

---

## Verification note (caught during consolidation)

The Swift `Content-Length`-overflow test originally used `URLSession`, which silently **rewrites `Content-Length` to match the body** — so it asserted behavior it couldn't actually drive, and failed at runtime (stored 11 bytes, expected 5). The fix was correct; the *test* couldn't reach it. Rewrote it to speak HTTP over a raw loopback POSIX socket so it genuinely sends a false `Content-Length` and verifies the server stores exactly the advertised bytes. **This is why the full build+run pass mattered** — the agents wrote Swift tests without compiling them.

## Notable items flagged but deliberately NOT changed
- **CloudSync bookmark merge is union-only by design** — a bookmark deleted on one device can be re-added from another's copy (non-destructive cross-device tradeoff).
- **Sampler has no auth / binds localhost-only** — destructive routes (`/api/voices/delete`) are unauthenticated; acceptable for a local dev tool but anything that can reach `localhost:8765` can delete voices.
- **`tts.py` uses `subprocess(shell=True)`** but every interpolated value is `shlex.quote`d — verified not injectable.
- A handful of cosmetic/unreachable edge cases (NaN from a corrupt pref, 32-bit WAV size overflow only past ~6 h/chapter, stereo→mono downmix) — left to avoid risky behavior changes.
