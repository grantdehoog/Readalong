import XCTest
@testable import Readalong

/// Second-pass audit tests for the Create-tab **book-creation flow and voice management**: the parts
/// that are pure / unit-testable without a socket, a key, or the Keychain. These deliberately cover
/// edges the first-pass suites (`CreateTests`, `Audit_KeychainStoreTests`, `BookGenFlowTests`,
/// `Audit2_ModelDeepTests`, `BookSetupTests`) leave open:
///   * `ApiKeyStore.parseKeyCSV` precedence / multi-row / port / single-quote / blank-endpoint edges,
///   * `VoiceStore` sample-file round-trips on disk (save → resolve → delete) and its validation guards
///     (rename trims + rejects blank; update/saveSample no-op for an unknown id),
///   * `Voice` model edges (`bundledSampleURL` kind gating + lowercasing, Codable for a cloned voice
///     and legacy JSON missing the newer optional fields),
///   * `BookProject` next/later/pending chapter selection at boundaries (next is the LAST chapter;
///     interleaved done/failed) feeding the Chapters-stage UI.
///
/// IMPORTANT (per the test brief): the tvOS unit-test host is an UNSIGNED simulator with no keychain
/// entitlement, so nothing here touches `Keychain`/`SecItem*` round-trips — `ApiKeyStore`'s pure
/// CSV/normalization logic is exercised instead. `HoldToConfirmButton`'s hold/cancel logic lives in a
/// private `ButtonStyle.Content` with view-local `@State` driven by the focus engine's `isPressed`, so
/// it has no host-free seam to assert against here (it's covered by the press-edge contract +
/// `// VERIFY ON DEVICE`); the cancel-vs-fire hardening this pass added is documented at its call site.
final class Audit2_CreateVoicesTests: ReadalongTestCase {

    // MARK: - ApiKeyStore.parseKeyCSV — uncovered precedence / format edges

    /// Both a `dashScope` AND an `openAiCompatible` row are present: the explicit `dashScope` endpoint
    /// WINS (it's the canonical base the key targets); the derived-from-OpenAI fallback is not used.
    func testParseKeyCSVPrefersExplicitDashScopeOverDerivedOpenAI() throws {
        let csv = """
        apiKey,sk-ws-BOTH
        openAiCompatible,https://wrong-host.example.com/compatible-mode/v1
        dashScope,https://right-host.example.com/api/v1
        """
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-BOTH")
        XCTAssertEqual(parsed.baseURL, "https://right-host.example.com/api/v1",
                       "the explicit dashScope endpoint must win over the OpenAI-derived one")
    }

    /// A blank/whitespace `dashScope` value is treated as absent (the value guard skips it), so the
    /// base URL falls back to the OpenAI-compatible host — not to an empty/garbage endpoint.
    func testParseKeyCSVBlankDashScopeFallsBackToDerivedOpenAI() throws {
        let csv = "apiKey,sk-ws-BLANK\ndashScope,   \nopenAiCompatible,https://h.example.com/compatible-mode/v1\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-BLANK")
        XCTAssertEqual(parsed.baseURL, "https://h.example.com/api/v1")
    }

    /// A non-default PORT on the OpenAI-compatible URL is preserved when deriving the DashScope base
    /// (the workspace may sit behind a custom port), so the key still targets the right endpoint.
    func testParseKeyCSVDerivedBasePreservesPort() throws {
        let csv = "apiKey,sk-ws-PORT\nopenAiCompatible,https://host.example.com:8443/compatible-mode/v1\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.baseURL, "https://host.example.com:8443/api/v1")
    }

    /// When the file lists the key twice (hand-edited copies do this), the LAST non-empty `apiKey`
    /// wins — later assignments overwrite — so a trailing corrected key is honored. A subsequent EMPTY
    /// apiKey row never clobbers a real one (the empty-value guard drops it).
    func testParseKeyCSVLastNonEmptyApiKeyWinsAndEmptyDoesNotClobber() throws {
        let twice = "apiKey,sk-ws-FIRST\napiKey,sk-ws-SECOND\n"
        XCTAssertEqual(try XCTUnwrap(ApiKeyStore.parseKeyCSV(twice)).key, "sk-ws-SECOND")

        let thenEmpty = "apiKey,sk-ws-REAL\napiKey,   \n"
        XCTAssertEqual(try XCTUnwrap(ApiKeyStore.parseKeyCSV(thenEmpty)).key, "sk-ws-REAL",
                       "a later blank apiKey row must not wipe out a real key")
    }

    /// Single-quoted cells are unquoted just like double-quoted ones (the export/edit tools vary),
    /// and surrounding whitespace inside the quotes is trimmed.
    func testParseKeyCSVUnquotesSingleQuotedCells() throws {
        let csv = "'apiKey',' sk-ws-SINGLE '\n'dashScope','https://q.example.com/api/v1'\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-SINGLE")
        XCTAssertEqual(parsed.baseURL, "https://q.example.com/api/v1")
    }

    /// An `openAiCompatible` value with no host (so nothing to derive a base from) yields a nil base
    /// URL rather than a malformed `…/api/v1` — the store then keeps its internal default.
    func testParseKeyCSVUnparseableOpenAIYieldsNilBase() throws {
        let csv = "apiKey,sk-ws-NOHOST\nopenAiCompatible,not-a-url\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-NOHOST")
        XCTAssertNil(parsed.baseURL)
    }

    /// A CSV-derived endpoint carrying a custom port flows all the way through `applyFromCSV` into the
    /// resolved TTS endpoint (normalized, port intact) — the contract the live client depends on.
    @MainActor
    func testApplyFromCSVPortEndpointResolvesIntoTTSURL() {
        let store = ApiKeyStore()
        defer { store.clearKey() }
        store.applyFromCSV(key: "sk-ws-PORTED", baseURL: "https://host.example.com:8443/api/v1/")
        XCTAssertEqual(store.baseURL, "https://host.example.com:8443/api/v1")
        XCTAssertEqual(store.ttsURL?.absoluteString,
                       "https://host.example.com:8443/api/v1/services/aigc/multimodal-generation/generation")
        XCTAssertEqual(store.enrollmentURL?.absoluteString,
                       "https://host.example.com:8443/api/v1/services/audio/tts/customization")
    }

    // MARK: - VoiceStore — on-disk sample round-trip + validation guards

    /// A fresh scratch suite for an isolated `VoiceStore`, restored on `defer`. Mirrors the helper in
    /// `CreateTests` (kept local — the shared test files are off-limits to edit).
    @MainActor
    private func freshVoiceSuite() -> (UserDefaults, () -> Void) {
        let name = "audit2.create.voices.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        let prev = VoiceStore.defaults
        VoiceStore.defaults = suite
        return (suite, { VoiceStore.defaults = prev; suite.removePersistentDomain(forName: name) })
    }

    /// `saveSample` writes the WAV under a stable per-voice name, records the basename on the voice, and
    /// `Voice.sampleURL` resolves to that on-disk file. `delete` then removes both the voice AND its
    /// sample file (so a discarded voice leaves nothing behind). A full disk round-trip.
    @MainActor
    func testSaveSampleWritesFileAndDeleteRemovesIt() throws {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }
        let store = VoiceStore()

        let v = Voice(name: "Disk RT", kind: .cloned, providerVoiceId: "qwen-tts-vc-rt",
                      model: DashScopeClient.defaultVCTargetModel)
        store.add(v)
        // Clean the file up even if an assertion fails partway.
        let expectedURL = VoiceStore.samplesDir.appendingPathComponent("sample-\(v.id).wav")
        defer { try? FileManager.default.removeItem(at: expectedURL) }

        let wav = Data("RIFF----audio-bytes".utf8)
        let savedURL = try XCTUnwrap(store.saveSample(wav, for: v.id), "saveSample should return a URL")
        XCTAssertEqual(savedURL, expectedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))

        let reloaded = try XCTUnwrap(store.voice(id: v.id))
        XCTAssertEqual(reloaded.sampleFile, "sample-\(v.id).wav")
        XCTAssertEqual(try XCTUnwrap(reloaded.sampleURL), savedURL, "sampleURL resolves to the saved file")
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(reloaded.sampleURL)), wav)

        store.delete(id: v.id)
        XCTAssertNil(store.voice(id: v.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: savedURL.path),
                       "deleting a voice must remove its sample file too")
    }

    /// `saveSample` for an unknown voice id is a no-op: it returns nil and writes nothing. (Guards the
    /// auto-enroll race where a sample could arrive for a voice that was just deleted.)
    @MainActor
    func testSaveSampleForUnknownVoiceIsNoOp() {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }
        let store = VoiceStore()
        let ghostId = "no-such-voice-\(UUID().uuidString)"
        let url = store.saveSample(Data("x".utf8), for: ghostId)
        XCTAssertNil(url)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: VoiceStore.samplesDir.appendingPathComponent("sample-\(ghostId).wav").path))
    }

    /// `rename` trims surrounding whitespace and REJECTS a blank/whitespace-only name (the rename sheet
    /// disables Save for blanks, and the store re-guards) — so a voice can never be renamed to "".
    @MainActor
    func testRenameTrimsAndRejectsBlank() {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }
        let store = VoiceStore()
        let v = Voice(name: "Original", kind: .designed, providerVoiceId: "Ethan", designPrompt: "calm")
        store.add(v)

        store.rename(id: v.id, to: "   New Name  ")
        XCTAssertEqual(store.voice(id: v.id)?.name, "New Name", "rename should trim whitespace")

        store.rename(id: v.id, to: "    ")
        XCTAssertEqual(store.voice(id: v.id)?.name, "New Name", "a blank rename must be rejected")
        store.rename(id: v.id, to: "")
        XCTAssertEqual(store.voice(id: v.id)?.name, "New Name", "an empty rename must be rejected")
    }

    /// `update` replaces a voice matched by id and is a no-op for an id that isn't present (so a stale
    /// edit can't resurrect a deleted voice).
    @MainActor
    func testUpdateReplacesByIdAndNoOpsForUnknown() {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }
        let store = VoiceStore()
        let before = store.voices.count

        let v = Voice(name: "Edit me", kind: .designed, providerVoiceId: "Ethan", designPrompt: "calm")
        store.add(v)
        var edited = v; edited.name = "Edited"; edited.tone = "Warm"
        store.update(edited)
        XCTAssertEqual(store.voice(id: v.id)?.name, "Edited")
        XCTAssertEqual(store.voice(id: v.id)?.tone, "Warm")

        let ghost = Voice(id: "ghost-\(UUID().uuidString)", name: "Nope", kind: .cloned,
                          providerVoiceId: "vc-x")
        store.update(ghost)                              // unknown id → nothing added/changed
        XCTAssertNil(store.voice(id: ghost.id))
        XCTAssertEqual(store.voices.count, before + 1, "only the one added voice should exist")
    }

    // MARK: - Voice model edges (bundled-sample gating, Codable)

    /// `bundledSampleURL` is gated on `.preset`: a designed or cloned voice never resolves a bundled
    /// clip (it has no shipped sample), so the audition path falls through to a real synth for them.
    func testBundledSampleURLNilForNonPresetVoices() {
        let designed = Voice(name: "D", kind: .designed, providerVoiceId: "Ethan",
                             instructions: "Speak slowly.")
        let cloned = Voice(name: "C", kind: .cloned, providerVoiceId: "qwen-tts-vc-1")
        XCTAssertNil(designed.bundledSampleURL)
        XCTAssertNil(cloned.bundledSampleURL)
    }

    /// A preset's bundled sample is looked up by the LOWERCASED provider id (`preset-jennifer.wav`),
    /// so the shipped lowercase filenames are found regardless of the id's display casing.
    @MainActor
    func testPresetBundledSampleUsesLowercasedId() throws {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }
        let store = VoiceStore()
        let jennifer = try XCTUnwrap(store.voices.first { $0.name == "Jennifer" })
        // The seeded preset resolves a bundled sample (the file ships lowercased).
        XCTAssertNotNil(jennifer.bundledSampleURL)
        // A preset record whose providerVoiceId is upper/mixed-case still resolves the lowercased file.
        let mixed = Voice(name: "Jennifer", kind: .preset, providerVoiceId: "JENNIFER")
        XCTAssertEqual(mixed.bundledSampleURL, jennifer.bundledSampleURL)
    }

    /// A CLONED voice (no `instructions`, no `tone`/`gender`) round-trips cleanly through JSON, and the
    /// optional style fields stay nil — so the common non-styled voice encodes/decodes losslessly.
    func testClonedVoiceRoundTripsWithNilStyleFields() throws {
        let v = Voice(name: "My clone", kind: .cloned, providerVoiceId: "qwen-tts-vc-abc",
                      model: "qwen3-tts-vc-2026-01-22",
                      designPrompt: "Cloned from a user-provided voice sample.")
        let back = try JSONDecoder().decode(Voice.self, from: try JSONEncoder().encode(v))
        XCTAssertEqual(back.kind, .cloned)
        XCTAssertEqual(back.providerVoiceId, "qwen-tts-vc-abc")
        XCTAssertEqual(back.model, "qwen3-tts-vc-2026-01-22")
        XCTAssertNil(back.instructions)
        XCTAssertNil(back.tone)
        XCTAssertNil(back.gender)
        XCTAssertNil(back.sampleFile)
    }

    /// Backward compatibility: a Voice JSON written before the `gender`/`tone`/`sampleFile`/`model`
    /// fields existed still decodes (they're optional + `decodeIfPresent`, defaulting nil) — so an old
    /// persisted voices list never fails to load.
    func testLegacyVoiceJSONWithoutNewerFieldsDecodes() throws {
        let legacy = #"{"id":"old-1","name":"Legacy","kind":"preset","providerVoiceId":"Ethan","createdAt":0}"#
        let v = try JSONDecoder().decode(Voice.self, from: Data(legacy.utf8))
        XCTAssertEqual(v.name, "Legacy")
        XCTAssertEqual(v.kind, .preset)
        XCTAssertNil(v.model)
        XCTAssertNil(v.gender)
        XCTAssertNil(v.tone)
        XCTAssertNil(v.sampleFile)
        XCTAssertNil(v.instructions)
    }

    // MARK: - BookProject chapter selection at boundaries (Chapters-stage UI source of truth)

    private func chap(_ title: String, _ status: ChapterGenStatus) -> ProjectChapter {
        ProjectChapter(title: title, text: "Body of \(title).", status: status)
    }

    /// When the only not-done chapter is the LAST one, it's offered next and `laterPendingChapters` is
    /// empty — so the "after this, N more remain" line correctly disappears on the final chapter.
    func testLaterPendingEmptyWhenNextIsLastChapter() {
        let p = BookProject(title: "Almost done", author: "A",
                            chapters: [chap("1", .done), chap("2", .done), chap("3", .pending)])
        XCTAssertEqual(p.nextChapterToGenerate?.title, "3")
        XCTAssertTrue(p.laterPendingChapters.isEmpty, "no chapters remain after the last one")
        XCTAssertEqual(p.pendingChapters.map(\.title), ["3"])
        XCTAssertFalse(p.allGenerated)
        XCTAssertTrue(p.anyGenerated)
    }

    /// Interleaved done/failed/pending: the FIRST non-done chapter (a failed one here) is offered next,
    /// and `laterPendingChapters` lists only the still-pending chapters AFTER it — skipping any later
    /// `.done` chapter — so the remaining-work picture is exact for a partially-generated book.
    func testInterleavedStatusesSelectFirstNonDoneAndCountLaterPendingOnly() {
        let p = BookProject(title: "Mixed", author: "A",
                            chapters: [chap("1", .done), chap("2", .failed),
                                       chap("3", .done), chap("4", .pending)])
        XCTAssertEqual(p.nextChapterToGenerate?.title, "2", "failed counts as not-done and comes first")
        XCTAssertEqual(p.laterPendingChapters.map(\.title), ["4"],
                       "only still-pending chapters after the next one; the later .done (3) is excluded")
        XCTAssertEqual(p.pendingChapters.map(\.title), ["2", "4"])
        XCTAssertEqual(p.generatedCount, 2)
    }

    /// `effectiveVoiceId` prefers the live `currentVoiceId` and falls back to the creation-time
    /// `voiceId`; the initializer also seeds `currentVoiceId` from `voiceId` when not given — so the
    /// Chapters-stage narrator is well-defined for a freshly-created project.
    func testEffectiveVoiceIdPrefersCurrentThenCreationVoice() {
        let fresh = BookProject(title: "T", author: "A", voiceId: "creation-voice")
        XCTAssertEqual(fresh.currentVoiceId, "creation-voice", "init seeds currentVoiceId from voiceId")
        XCTAssertEqual(fresh.effectiveVoiceId, "creation-voice")

        let switched = BookProject(title: "T", author: "A",
                                   voiceId: "creation-voice", currentVoiceId: "switched-voice")
        XCTAssertEqual(switched.effectiveVoiceId, "switched-voice")
    }
}
