# Readalong · Apple TV (tvOS 26, Liquid Glass)

A native **tvOS / SwiftUI** port of the Readalong audiobook-reader prototype — a synced-text
("lyric-style") reader with a real **Liquid Glass** transport bar. It bundles the project's own
generated *East of Eden* narration and highlights each sentence in time with playback.

Design language is adapted from the web prototype (`../prototype`) — near-black background with
cyan/green blooms, dark-first glass surfaces — and the tvOS Liquid Glass transport-bar idea from
[jmhunter83/reefy](https://github.com/jmhunter83/reefy). Apps content/data is the project's own
TTS pipeline output.

## Screens

- **Library** — brand header, a *Continue Listening* hero (real Bierstadt cover art), and a grid of
  books. Landing focus is the hero's **Resume** button (like the Apple TV app).
- **Now Reading** — large cover + title/author + model chip on the left; a synced reading panel on
  the right where the active sentence brightens with a cyan caret and the list auto-scrolls; a
  floating **Liquid Glass transport bar** (scrubber, ⟲15 / play-pause / 30⟳, speed, time).
  **Immersive mode:** move focus *up* onto the reading panel and everything else — cover, transport,
  background — fades away so only the text remains, enlarged, scrolling with the audio. Press *down*
  to bring the controls back.
- **Settings** — manual **Light / Dark** appearance toggle (default dark), playback speed, and
  skip-back / skip-forward intervals. All live and wired to the player.

## Light & dark mode

Manual toggle in Settings, defaulting to dark. Liquid Glass materials and `.primary`/`.secondary`
text adapt automatically via `preferredColorScheme`; backgrounds, surfaces and control fills are
theme-aware (`ColorScheme` helpers in `Theme.swift`).

## Content

- `Readalong/Resources/eoe_sentence.{wav,json}` — *East of Eden*, Ch. 1, sentence-level sync
  (Qwen3-TTS 1.7B VoiceDesign), ~34 s. **Real audio + real sync.**
- `Readalong/Resources/eoe_paragraph.{wav,json}` — paragraph-level sync, ~4 min.
- Four public-domain classics (Moby-Dick, Pride and Prejudice, A Tale of Two Cities, Frankenstein)
  use generated gradient covers and a virtual clock to demo the read-along surface.

## Build & run

```bash
python3 scaffold.py        # regenerates Readalong.xcodeproj + Assets.xcassets (re-runnable)

xcodebuild -project Readalong.xcodeproj -scheme Readalong -configuration Debug \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation)' \
  -derivedDataPath build build

xcrun simctl boot "Apple TV 4K (3rd generation)" ; open -a Simulator
xcrun simctl install booted build/Build/Products/Debug-appletvsimulator/Readalong.app
xcrun simctl launch booted com.readalong.tv
```

Open `Readalong.xcodeproj` in Xcode 26 and press Run for the normal workflow.

### Tests

```bash
xcodebuild -project Readalong.xcodeproj -scheme Readalong -configuration Debug \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation)' \
  -derivedDataPath build test
```

`ReadalongTests` (added to `scaffold.py`, so it survives regeneration) covers the
Wi-Fi import: package validation + every `installFromStaging` error case, the pure
HTTP head parser (incl. path-traversal sanitisation), and **end-to-end uploads over
a real loopback socket** (PUT files → POST `/import`, missing-files → 400, reupload
overwrite, `OPTIONS` → 204, empty PUT → 411). 22 tests.

### Screenshot deep-links (launch args)

```bash
xcrun simctl launch booted com.readalong.tv screen=reader book=eoe time=16 theme=dark
# screen = library | reader | settings   book = <id>   chapter = <index>   time = <seconds>
# playing = 1   immersive = 1   theme = dark | light   present = import
```

## Liquid Glass APIs used (tvOS 26)

`.glassEffect(_:in:)`, `Glass.regular/.tint()`, `GlassEffectContainer`, `.buttonStyle(.glassProminent)`,
plus the tvOS focus engine (`@FocusState`, `@Environment(\.isFocused)`, `.focusSection()`,
`.prefersDefaultFocus(in:)`). Slider is intentionally avoided (unavailable on tvOS) — the scrubber is a
custom progress track and seeking is via the skip buttons.

Requires Xcode 26 / tvOS 26 SDK.

## Features

- **Chapters** — books carry multiple chapters; the reader has chapter prev/next and auto-advances.
- **Focus mode** — a dedicated *Focus* button enters an immersive reader (cover, transport and
  background fade); it has its own play/pause, skip, bookmark and Exit, and Menu also exits. Long
  paragraphs are split into sentences with interpolated timing so the highlight scrolls *through*
  them.
- **Sleep timer** — cycles Off → 5/10/15/30/45/60 min; pauses on expiry. The countdown is dimmed
  until the control is focused (so it doesn't nag you while reading).
- **Settings** — Light/Dark, **reading size** (S/M/L/XL), **granular playback speed** (0.5–2.0×
  stepper), skip-back/forward intervals. Persisted.
- **Add Book (Wi-Fi upload)** — modelled on VLC for Apple TV's "Wi-Fi Upload". The first library
  tile starts a temporary on-device web server (`UploadServer.swift`, Network framework) and shows a
  URL + QR; open it on a computer/phone on the same network. The page is **drag-and-drop** with
  per-file progress bars and validation — drop your `readalong.json` package (the wav/sync/cover it
  references) and it uploads + imports, no external hosting. Files land in Application Support and the
  book appears immediately. Hardened to **work consistently and fail gracefully**: large uploads
  stream straight to disk (never fully buffered in memory); each connection retains itself for its
  lifetime; the port is read back from the bound listener with an ephemeral-port fallback so it can't
  get wedged; disk-write failures surface as HTTP 5xx (no silent "ok"); uploaded names are
  sanitised against path traversal; `Expect: 100-continue` is honoured (so `curl` and other clients
  don't stall); and `/import` returns JSON so the page reports the exact missing files. The
  `readalong-audiobook` skill in `.claude/skills/` documents authoring packages.
- **Metadata from the package** — each reading shows the **TTS model** and **voice name** it was
  produced with (from `readalong.json` / the bundled book definition).

## Apple compliance notes

- `Info.plist` declares `UIBackgroundModes: audio`, `ITSAppUsesNonExemptEncryption: false`, and
  `NSAppTransportSecurity → NSAllowsLocalNetworking` (for importing from a LAN host).
- A tvOS **App Icon + Top Shelf** Brand Assets set is generated by `make_icons.swift` + `scaffold.py`.
- Icon-only controls carry VoiceOver `accessibilityLabel`s; the reading-size setting aids Dynamic-Type
  legibility; the UI is dark/light aware and uses system materials.
- **Content rights:** the bundled *East of Eden* narration is for local demo only — the text is still
  under copyright (Steinbeck, 1952). For any App Store build, ship only public-domain or licensed
  texts (the other sample titles — Moby-Dick, Pride and Prejudice, etc. — are public domain).
