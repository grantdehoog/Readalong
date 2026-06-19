import XCTest
@testable import Readalong

/// Tests for the Create-tab Phase A building blocks that are pure / unit-testable without the
/// network: the cost estimator (mirrors pricing.py), the API-key/endpoint store, the voice store's
/// preset seeding + CRUD, and the UploadServer's new voice-sample / voice-download handle paths.
///
/// The DashScope *network* paths cannot be runtime-verified here (no key, real calls cost money);
/// they're covered by construction against the proven Python client. See the client's
/// `// VERIFY ON DEVICE` notes.
final class CreateTests: XCTestCase {

    // MARK: - CostEstimator (mirrors src/readalong/pricing.py)

    func testTTSCostMatchesPythonRate() {
        // pricing.py: TTS_USD_PER_1K_CHARS = 0.013 → per-char = 0.013/1000.
        let cost = CostEstimator.estimateTTSCost(numChars: 1000)
        XCTAssertEqual(cost, 0.013, accuracy: 1e-9)
        XCTAssertEqual(CostEstimator.estimateTTSCost(numChars: 0), 0, accuracy: 1e-12)
        XCTAssertEqual(CostEstimator.estimateTTSCost(numChars: -50), 0, accuracy: 1e-12) // clamps
    }

    func testLLMCostPricedSeparately() {
        // input $0.40/1M, output $1.20/1M.
        let cost = CostEstimator.estimateLLMCost(inputTokens: 1_000_000, outputTokens: 1_000_000)
        XCTAssertEqual(cost, 0.40 + 1.20, accuracy: 1e-9)
    }

    func testWithMarkupAddsTwentyPercent() {
        XCTAssertEqual(CostEstimator.withMarkup(1.0), 1.20, accuracy: 1e-9)
        XCTAssertEqual(CostEstimator.withMarkup(1.0, pct: 0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(CostEstimator.withMarkup(1.0, pct: -1), 1.0, accuracy: 1e-9) // never below cost
    }

    func testEstimateBookMatchesPythonShape() {
        // Mirrors pricing.estimate_book: chars exact, tokens ~chars/4, output 0.85*input.
        let text = String(repeating: "a", count: 4000)
        let e = CostEstimator.estimateBook(text: text)
        XCTAssertEqual(e.chars, 4000)
        XCTAssertEqual(e.estTTS, 4000 * (0.013 / 1000), accuracy: 1e-9)
        // input tokens = 4000/4 = 1000; output = 850.
        let expectedLLM = 1000 * (0.40 / 1_000_000) + 850 * (1.20 / 1_000_000)
        XCTAssertEqual(e.estLLM, expectedLLM, accuracy: 1e-12)
        XCTAssertEqual(e.totalWithMarkup, (e.estTTS + e.estLLM) * 1.20, accuracy: 1e-12)
    }

    @MainActor
    func testTTSEstimateStringIsFriendly() {
        let s = CostEstimator.ttsEstimateString(numChars: 50)
        XCTAssertTrue(s.contains("incl. 20%"), s)
        XCTAssertTrue(s.hasPrefix("≈ $"), s)
    }

    /// The model-aware TTS cost applies the instruct upcharge for the instruct model and the plain
    /// flash rate for everything else (flash, cloned VC model, nil) — so an audiobook preset estimates
    /// a touch higher than Jennifer/Ryan or a cloned voice (task 3).
    @MainActor
    func testTTSCostAppliesInstructUpchargeOnlyForInstructModel() {
        let plain = CostEstimator.estimateTTSCost(numChars: 1000)
        // Instruct model → +instructUpchargePct over the flash rate.
        let instruct = CostEstimator.estimateTTSCost(numChars: 1000, model: DashScopeClient.instructTTSModel)
        XCTAssertEqual(instruct, plain * (1 + CostEstimator.instructUpchargePct), accuracy: 1e-12)
        XCTAssertGreaterThan(instruct, plain)
        // Flash, cloned VC, and nil all bill the plain rate (no upcharge).
        XCTAssertEqual(CostEstimator.estimateTTSCost(numChars: 1000, model: DashScopeClient.defaultTTSModel), plain, accuracy: 1e-12)
        XCTAssertEqual(CostEstimator.estimateTTSCost(numChars: 1000, model: DashScopeClient.defaultVCTargetModel), plain, accuracy: 1e-12)
        XCTAssertEqual(CostEstimator.estimateTTSCost(numChars: 1000, model: nil), plain, accuracy: 1e-12)
        XCTAssertTrue(CostEstimator.isInstructModel(DashScopeClient.instructTTSModel))
        XCTAssertFalse(CostEstimator.isInstructModel(DashScopeClient.defaultTTSModel))
        // The friendly string keeps the markup label and is at least the plain string's amount.
        let s = CostEstimator.ttsEstimateString(numChars: 1000, model: DashScopeClient.instructTTSModel)
        XCTAssertTrue(s.contains("incl. 20%"), s)
    }

    /// Every preset now seeds with the instruct model + its own per-voice DESCRIPTION (not a pacing
    /// directive), and synthesizes with the optimizer OFF so the description is used verbatim. This is
    /// the per-voice model/instruction the BookGenerator passes into `synthesize` for ALL voices; Kai
    /// and Jennifer carry DIFFERENT descriptions, proving each is its own.
    @MainActor
    func testEveryPresetBuildsInstructSynthBodyWithItsDescriptionVerbatim() throws {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }
        let store = VoiceStore()
        let kai = try XCTUnwrap(store.voices.first { $0.providerVoiceId == "Kai" })
        let jennifer = try XCTUnwrap(store.voices.first { $0.providerVoiceId == "Jennifer" })

        // Kai → instruct model + its own description, optimizer off.
        let kaiBody = DashScopeClient.buildSynthBody(text: "A line.", voice: kai.providerVoiceId,
                                                     model: kai.model, instructions: kai.instructions)
        XCTAssertEqual(kaiBody["model"] as? String, DashScopeClient.instructTTSModel)
        let kaiInput = try XCTUnwrap(kaiBody["input"] as? [String: Any])
        XCTAssertEqual(kaiInput["instructions"] as? String, kai.instructions)
        XCTAssertFalse((kai.instructions ?? "").isEmpty)
        XCTAssertEqual(kaiInput["optimize_instructions"] as? Bool, false)

        // Jennifer → also the instruct model + her own (different) description, optimizer off.
        let jenBody = DashScopeClient.buildSynthBody(text: "A line.", voice: jennifer.providerVoiceId,
                                                     model: jennifer.model, instructions: jennifer.instructions)
        XCTAssertEqual(jenBody["model"] as? String, DashScopeClient.instructTTSModel)
        let jenInput = try XCTUnwrap(jenBody["input"] as? [String: Any])
        XCTAssertEqual(jenInput["instructions"] as? String, jennifer.instructions)
        XCTAssertFalse((jennifer.instructions ?? "").isEmpty)
        XCTAssertEqual(jenInput["optimize_instructions"] as? Bool, false)

        // The descriptions are per-voice, not a single shared directive.
        XCTAssertNotEqual(kai.instructions, jennifer.instructions)
    }

    /// Every seeded preset resolves to a BUNDLED audition sample (`preset-<lowercased id>.wav`) so
    /// auditioning a preset plays instantly/free — confirms the 8 ids map to shipped files (task 5).
    @MainActor
    func testEverySeededPresetResolvesToABundledSample() {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }
        let store = VoiceStore()
        for p in store.voices.filter({ $0.kind == .preset }) {
            XCTAssertNotNil(p.bundledSampleURL, "missing bundled sample for preset \(p.name)")
        }
    }

    // MARK: - ApiKeyStore endpoint builders (mirror cloud_config.py)

    @MainActor
    func testEndpointBuildersMatchPython() {
        let store = ApiKeyStore()
        store.baseURL = "https://example.test/api/v1/"   // trailing slash should be normalized
        XCTAssertEqual(store.baseURL, "https://example.test/api/v1")
        XCTAssertEqual(store.ttsURL?.absoluteString,
                       "https://example.test/api/v1/services/aigc/multimodal-generation/generation")
        XCTAssertEqual(store.enrollmentURL?.absoluteString,
                       "https://example.test/api/v1/services/audio/tts/customization")
        // JSON content type is always present in the auth headers (key-independent).
        XCTAssertEqual(store.authHeaders()["Content-Type"], "application/json")
    }

    @MainActor
    func testApiKeyKeychainRoundTrip() throws {
        // The Keychain is the store's source of truth for the key. On a REAL Apple TV this round-
        // trips (the brief confirms "Keychain ✅"); the tvOS *simulator* Keychain can refuse
        // generic-password writes without a keychain-access-group entitlement, so skip rather than
        // fail there — we still assert the contract whenever the write actually persists.
        let account = "create.tests.key.\(UUID().uuidString)"
        guard Keychain.set("sk-test-123", account: account) else {
            throw XCTSkip("Keychain writes are unavailable in this environment (tvOS simulator).")
        }
        defer { Keychain.delete(account: account) }
        XCTAssertEqual(Keychain.get(account: account), "sk-test-123")

        // Same contract via the store: set → isConfigured + Bearer header; clear → not configured.
        let store = ApiKeyStore()
        store.apiKey = "sk-store-456"
        if store.isConfigured {     // only meaningful when the Keychain accepted the write
            XCTAssertEqual(store.authHeaders()["Authorization"], "Bearer sk-store-456")
            store.clearKey()
            XCTAssertFalse(store.isConfigured)
        }
    }

    // MARK: - API-key CSV parsing (Alibaba Model Studio export)

    /// The canonical export shape from the brief: two columns, no header, `dashScope` present.
    func testParseKeyCSVValidExtractsKeyAndDashScopeBase() throws {
        let csv = """
        id,374447
        apiKey,sk-ws-XXXXXXXX
        apiHost,ws-xxxx.ap-southeast-1.maas.aliyuncs.com
        openAiCompatible,https://ws-xxxx.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1
        dashScope,https://ws-xxxx.ap-southeast-1.maas.aliyuncs.com/api/v1
        description,claude
        workspaceName,Default Workspace
        workspaceId,ws-xxxx
        """
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-XXXXXXXX")
        // The workspace `dashScope` endpoint is used as the base URL when present.
        XCTAssertEqual(parsed.baseURL, "https://ws-xxxx.ap-southeast-1.maas.aliyuncs.com/api/v1")
    }

    /// No `apiKey` row → reject clearly (nil) so the caller can show a real error.
    func testParseKeyCSVMissingApiKeyReturnsNil() {
        let csv = "id,1\nworkspaceName,Default Workspace\ndescription,nope\n"
        XCTAssertNil(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertNil(ApiKeyStore.parseKeyCSV(""))            // empty file
        XCTAssertNil(ApiKeyStore.parseKeyCSV("garbage without commas"))
    }

    /// Be tolerant: CRLF line endings, surrounding quotes, an optional header row, case-insensitive
    /// field names, blank/unknown rows, and values containing commas all parse correctly.
    func testParseKeyCSVToleratesCRLFQuotesHeaderAndCase() throws {
        let csv = "field,value\r\n\"ApiKey\",\" sk-ws-QUOTED \"\r\nDescription,\"hello, world\"\r\n\r\nDASHSCOPE,https://h.example/api/v1\r\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.key, "sk-ws-QUOTED")           // quotes + surrounding spaces trimmed
        XCTAssertEqual(parsed.baseURL, "https://h.example/api/v1")
    }

    /// Key present but no `dashScope` row and no usable `openAiCompatible` → baseURL nil so the store
    /// keeps its internal default.
    func testParseKeyCSVKeyOnlyHasNilBaseURL() throws {
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV("apiKey,sk-ws-ONLY\nid,5\n"))
        XCTAssertEqual(parsed.key, "sk-ws-ONLY")
        XCTAssertNil(parsed.baseURL)
    }

    /// When only `openAiCompatible` is present, derive the DashScope base (`…/api/v1`) from its host.
    func testParseKeyCSVDerivesBaseFromOpenAICompatible() throws {
        let csv = "apiKey,sk-ws-DERIVE\nopenAiCompatible,https://ws-abc.maas.aliyuncs.com/compatible-mode/v1\n"
        let parsed = try XCTUnwrap(ApiKeyStore.parseKeyCSV(csv))
        XCTAssertEqual(parsed.baseURL, "https://ws-abc.maas.aliyuncs.com/api/v1")
    }

    // MARK: - ApiKeyStore applies a CSV's endpoint (kept hidden from the UI, honored by the client)

    @MainActor
    func testApplyFromCSVUsesEndpointAndClearReverts() throws {
        let store = ApiKeyStore()
        store.applyFromCSV(key: "sk-ws-APPLY", baseURL: "https://ws-zzz.maas.aliyuncs.com/api/v1/")
        // The CSV endpoint becomes the effective base URL (trailing slash normalized away) so
        // DashScopeClient resolves requests against the workspace the key belongs to.
        XCTAssertEqual(store.baseURL, "https://ws-zzz.maas.aliyuncs.com/api/v1")
        XCTAssertEqual(store.ttsURL?.absoluteString,
                       "https://ws-zzz.maas.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation")
        // Clearing the key drops the CSV endpoint too — back to the internal default.
        store.clearKey()
        XCTAssertEqual(store.baseURL, ApiKeyStore.defaultBaseURL)

        // A CSV with no endpoint leaves the base URL at the default (nothing to override with).
        store.applyFromCSV(key: "sk-ws-NOBASE", baseURL: nil)
        XCTAssertEqual(store.baseURL, ApiKeyStore.defaultBaseURL)
        store.clearKey()
    }

    // MARK: - UploadServer API-key mode (pure handle path, no socket)

    func testApiKeyModeServesItsPage() {
        let server = UploadServer()
        server.startApiKeyMode()
        XCTAssertTrue(server.apiKeyMode)
        let page = server.handle(method: "GET", path: "/", body: Data())
        XCTAssertEqual(page.status, 200)
        let html = String(decoding: page.body, as: UTF8.self)
        // The page steers to the apiKey CSV and warns it's a real credential.
        XCTAssertTrue(html.localizedCaseInsensitiveContains("API Key"))
        XCTAssertTrue(html.contains(".csv"))
        server.stop()
    }

    // MARK: - VoiceStore (presets + CRUD) against a scratch UserDefaults

    /// A fresh suite for an isolated VoiceStore. Returns the suite + a restore closure to put the
    /// global `VoiceStore.defaults` back; the caller `defer`s the restore.
    @MainActor
    private func freshVoiceSuite() -> (UserDefaults, () -> Void) {
        let name = "create.tests.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        let prev = VoiceStore.defaults
        VoiceStore.defaults = suite
        return (suite, { VoiceStore.defaults = prev; suite.removePersistentDomain(forName: name) })
    }

    @MainActor
    func testVoiceStoreSeedsEightCuratedPresetsAndCRUD() {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }

        let store = VoiceStore()
        // The eight curated presets are seeded, each with the right provider id + non-empty gender/tone.
        let presets = store.voices.filter { $0.kind == .preset }
        XCTAssertEqual(presets.count, 8)
        let expected = ["Jennifer", "Ryan", "Neil", "Ethan", "Maia", "Serena", "Cherry", "Kai"]
        XCTAssertEqual(presets.map(\.providerVoiceId), expected)   // also pins display order
        for p in presets {
            XCTAssertEqual(p.name, p.providerVoiceId)              // name == API voice id
            XCTAssertFalse((p.gender ?? "").isEmpty, "\(p.name) missing gender")
            XCTAssertFalse((p.tone ?? "").isEmpty, "\(p.name) missing tone")
            XCTAssertNotNil(p.model)                              // self-describing synthesis model
        }

        // Every preset now renders on the INSTRUCT model with its own non-empty voice DESCRIPTION as
        // the instruction (a short natural-language description, not a pacing directive). No preset is
        // on the plain flash model anymore, and no two presets share the same description.
        var seenDescriptions = Set<String>()
        for name in ["Jennifer", "Ryan", "Neil", "Ethan", "Maia", "Serena", "Cherry", "Kai"] {
            let v = try! XCTUnwrap(presets.first { $0.providerVoiceId == name })
            XCTAssertEqual(v.model, DashScopeClient.instructTTSModel, "\(name) should use the instruct model")
            let desc = try! XCTUnwrap(v.instructions, "\(name) should carry a voice-description instruction")
            XCTAssertFalse(desc.isEmpty, "\(name)'s description should be non-empty")
            XCTAssertTrue(seenDescriptions.insert(desc).inserted, "\(name)'s description should be unique")
        }

        // The retired presets are gone (old invented-label set + the v1 ones swapped out in v2).
        for retired in ["Chelsie", "Vincent", "Aiden", "Katerina"] {
            XCTAssertFalse(store.voices.contains { $0.providerVoiceId == retired }, "\(retired) should be retired")
        }

        // Add a designed voice, rename it, then delete it.
        let v = Voice(name: "Test designed", kind: .designed, providerVoiceId: "Ethan",
                      designPrompt: "calm")
        store.add(v)
        XCTAssertNotNil(store.voice(id: v.id))
        store.rename(id: v.id, to: "Renamed")
        XCTAssertEqual(store.voice(id: v.id)?.name, "Renamed")
        store.delete(id: v.id)
        XCTAssertNil(store.voice(id: v.id))

        // Re-seeding (new instance on same suite, now at the current version) doesn't duplicate presets.
        let store2 = VoiceStore()
        XCTAssertEqual(store2.voices.filter { $0.kind == .preset }.count, 8)
    }

    /// Migration: a user already on the OLD presets (Ethan/Cherry/Serena/Chelsie/Vincent) plus their
    /// own designed + cloned voices. On load the preset set is REPLACED by the curated eight, the
    /// designed/cloned voices survive untouched, and nothing is duplicated.
    @MainActor
    func testMigrationReplacesOldPresetsButKeepsDesignedAndCloned() {
        let (suite, restore) = freshVoiceSuite()
        defer { restore() }

        // Seed the OLD persisted state directly into the suite: the v0 presets + a designed + a cloned.
        let oldPresets = [
            Voice(id: "preset.ethan",   name: "Warm narrator", kind: .preset, providerVoiceId: "Ethan"),
            Voice(id: "preset.cherry",  name: "Warm female",   kind: .preset, providerVoiceId: "Cherry"),
            Voice(id: "preset.serena",  name: "Calm",          kind: .preset, providerVoiceId: "Serena"),
            Voice(id: "preset.chelsie", name: "Bright",        kind: .preset, providerVoiceId: "Chelsie"),
            Voice(id: "preset.vincent", name: "Deep",          kind: .preset, providerVoiceId: "Vincent"),
        ]
        let myDesigned = Voice(name: "My designed", kind: .designed, providerVoiceId: "Cherry",
                               designPrompt: "soft late-night radio")
        let myCloned = Voice(name: "My clone", kind: .cloned,
                             providerVoiceId: "qwen-tts-vc-abc123", model: "qwen3-tts-vc-2025")
        let data = try! JSONEncoder().encode(oldPresets + [myDesigned, myCloned])
        suite.set(data, forKey: "create.voices.v1")
        VoiceStore._setPresetsVersionForTesting(0)   // simulate the pre-migration marker

        let store = VoiceStore()
        // Presets are now exactly the curated eight (old ones, incl. Chelsie/Vincent, removed).
        let presets = store.voices.filter { $0.kind == .preset }
        XCTAssertEqual(Set(presets.map(\.providerVoiceId)),
                       ["Jennifer", "Ryan", "Neil", "Ethan", "Maia", "Serena", "Cherry", "Kai"])
        // The user's own voices are preserved (by id), not duplicated.
        XCTAssertNotNil(store.voice(id: myDesigned.id))
        XCTAssertNotNil(store.voice(id: myCloned.id))
        XCTAssertEqual(store.voices.filter { $0.kind == .designed }.count, 1)
        XCTAssertEqual(store.voices.filter { $0.kind == .cloned }.count, 1)
        // No duplicate presets after migration + a second construction.
        let store2 = VoiceStore()
        XCTAssertEqual(store2.voices.filter { $0.kind == .preset }.count, 8)
    }

    /// A persisted default narrator pointing at a now-removed preset (Aiden, retired in the v2
    /// audiobook set) is reconciled to a present preset (Jennifer) by the migration; a default that
    /// still resolves (Ethan) is left alone.
    @MainActor
    func testMigrationReconcilesDanglingDefaultNarrator() {
        // Case 1: default pointed at a retired preset → falls back to the first present preset (Jennifer).
        do {
            let (suite, restore) = freshVoiceSuite()
            defer { restore() }
            suite.set("Aiden", forKey: "create.dashscope.defaultVoice")   // a v1 preset retired in v2
            VoiceStore._setPresetsVersionForTesting(1)                     // simulate upgrading from v1

            let store = VoiceStore()
            let resolved = suite.string(forKey: "create.dashscope.defaultVoice")
            XCTAssertNotEqual(resolved, "Aiden")                       // no longer dangling
            XCTAssertEqual(resolved, "Jennifer")                       // falls back to the first preset
            XCTAssertTrue(store.voices.contains { $0.providerVoiceId == resolved })  // points at a real voice
        }
        // Case 2: default still resolves (Ethan survives the curation) → untouched.
        do {
            let (suite, restore) = freshVoiceSuite()
            defer { restore() }
            suite.set("Ethan", forKey: "create.dashscope.defaultVoice")
            VoiceStore._setPresetsVersionForTesting(1)

            _ = VoiceStore()
            XCTAssertEqual(suite.string(forKey: "create.dashscope.defaultVoice"), "Ethan")
        }
    }

    /// `ApiKeyStore` independently refuses to surface a RETIRED preset id as the in-memory default
    /// narrator (belt-and-suspenders for the first launch after upgrading), but keeps a valid one.
    @MainActor
    func testApiKeyStoreIgnoresRetiredDefaultVoice() {
        let d = UserDefaults.standard
        let key = "create.dashscope.defaultVoice"
        let saved = d.string(forKey: key)
        defer { if let saved { d.set(saved, forKey: key) } else { d.removeObject(forKey: key) } }

        d.set("Vincent", forKey: key)                                  // a retired preset id
        XCTAssertEqual(ApiKeyStore().defaultVoiceId, ApiKeyStore.defaultVoiceId)  // not "Vincent"

        d.set("Serena", forKey: key)                                   // a current, valid voice
        XCTAssertEqual(ApiKeyStore().defaultVoiceId, "Serena")         // honored as-is
    }

    // MARK: - DashScopeClient styled-synth request body (pure, mirrors the verified instruct API)

    /// A plain synth (no instructions) targets the default flash model and sends NO style fields —
    /// `{ model: qwen3-tts-flash, input: { text, voice, language_type } }`.
    @MainActor
    func testPlainSynthBodyUsesFlashModelWithoutInstructions() throws {
        let body = DashScopeClient.buildSynthBody(text: "Hello there.", voice: "Ethan")
        XCTAssertEqual(body["model"] as? String, "qwen3-tts-flash")
        XCTAssertEqual(body["model"] as? String, DashScopeClient.defaultTTSModel)
        let input = try XCTUnwrap(body["input"] as? [String: Any])
        XCTAssertEqual(input["text"] as? String, "Hello there.")
        XCTAssertEqual(input["voice"] as? String, "Ethan")
        XCTAssertEqual(input["language_type"] as? String, "English")
        XCTAssertNil(input["instructions"])
        XCTAssertNil(input["optimize_instructions"])
    }

    /// A styled synth (non-empty instructions) targets the INSTRUCT model and includes
    /// `instructions` + `optimize_instructions = false` — the verified shape that actually changes
    /// delivery (the default flash model ignores instructions), with the optimizer off so the exact
    /// words are used.
    @MainActor
    func testStyledSynthBodyUsesInstructModelWithInstructions() throws {
        let directive = "Authoritative male documentary narrator with a deep, steady voice."
        let body = DashScopeClient.buildSynthBody(text: "A line.", voice: "Neil", instructions: directive)
        XCTAssertEqual(body["model"] as? String, "qwen3-tts-instruct-flash")
        XCTAssertEqual(body["model"] as? String, DashScopeClient.instructTTSModel)
        let input = try XCTUnwrap(body["input"] as? [String: Any])
        XCTAssertEqual(input["voice"] as? String, "Neil")
        XCTAssertEqual(input["instructions"] as? String, directive)
        XCTAssertEqual(input["optimize_instructions"] as? Bool, false)
    }

    /// Blank/whitespace-only instructions are treated as "no style": back to the flash model, no
    /// style fields (so an empty custom prompt never silently bills the instruct model for nothing).
    @MainActor
    func testWhitespaceInstructionsFallBackToPlainSynth() throws {
        let body = DashScopeClient.buildSynthBody(text: "Hi.", voice: "Ethan", instructions: "   \n  ")
        XCTAssertEqual(body["model"] as? String, DashScopeClient.defaultTTSModel)
        let input = try XCTUnwrap(body["input"] as? [String: Any])
        XCTAssertNil(input["instructions"])
        XCTAssertNil(input["optimize_instructions"])
    }

    /// An explicit `model` always wins — a cloned voice's `qwen3-tts-vc-*` model isn't overridden by
    /// the instruct model even when a style instruction is also supplied (style fields still attach,
    /// with the optimizer off).
    @MainActor
    func testExplicitModelOverridesInstructSelection() throws {
        let body = DashScopeClient.buildSynthBody(text: "Hi.", voice: "vc-abc",
                                                  model: "qwen3-tts-vc-2026-01-22",
                                                  instructions: "Speak warmly.")
        XCTAssertEqual(body["model"] as? String, "qwen3-tts-vc-2026-01-22")
        let input = try XCTUnwrap(body["input"] as? [String: Any])
        XCTAssertEqual(input["instructions"] as? String, "Speak warmly.")
        XCTAssertEqual(input["optimize_instructions"] as? Bool, false)
    }

    /// The styled-synth cost estimate is at least the plain estimate (instruct upcharge ≥ 0) and is
    /// still labelled with the standard markup percentage.
    func testStyledCostEstimateIsAtLeastPlainAndLabelled() {
        let plain = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: 80))
        let styledStr = CostEstimator.styledTTSEstimateString(numChars: 80)
        XCTAssertTrue(styledStr.contains("incl. 20%"), styledStr)
        let styled = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: 80) * (1 + CostEstimator.instructUpchargePct))
        XCTAssertGreaterThanOrEqual(styled, plain)
    }

    // MARK: - A designed Voice round-trips its style instruction + instruct model

    /// A designed voice persists its `instructions` (the style directive) and the instruct model, and
    /// they survive a JSON encode/decode. A voice persisted BEFORE the `instructions` field existed
    /// still decodes (the field defaults nil) — the backward-compat contract for the new field.
    @MainActor
    func testDesignedVoiceRoundTripsInstructionsAndModel() throws {
        let v = Voice(name: "Doc narrator", kind: .designed, providerVoiceId: "Neil",
                      model: DashScopeClient.instructTTSModel,
                      designPrompt: "Speak slowly in a deep, resonant voice.",
                      instructions: "Speak slowly in a deep, resonant voice.",
                      tone: "Deep, authoritative documentary")
        let data = try JSONEncoder().encode(v)
        let back = try JSONDecoder().decode(Voice.self, from: data)
        XCTAssertEqual(back.instructions, "Speak slowly in a deep, resonant voice.")
        XCTAssertEqual(back.model, "qwen3-tts-instruct-flash")
        XCTAssertEqual(back.tone, "Deep, authoritative documentary")
        XCTAssertEqual(back.kind, .designed)

        // Backward compatibility: a Voice JSON without the `instructions` key decodes with nil.
        let legacy = #"{"id":"x","name":"Old","kind":"designed","providerVoiceId":"Ethan","designPrompt":"calm","createdAt":0}"#
        let old = try JSONDecoder().decode(Voice.self, from: Data(legacy.utf8))
        XCTAssertNil(old.instructions)
        XCTAssertEqual(old.designPrompt, "calm")
    }

    // MARK: - UploadServer voice-download mode (pure handle path, no socket)

    func testDownloadModeServesPageAndFiles() {
        let server = UploadServer()
        let wav = Data("RIFF----fake".utf8)
        let json = Data(#"{"name":"My Voice"}"#.utf8)
        server.startDownloadMode(title: "My Voice", files: ["v.sample.wav": wav, "v.voice.json": json])
        XCTAssertTrue(server.isDownloadMode)

        // GET / returns the download page mentioning the title + links.
        let page = server.handle(method: "GET", path: "/", body: Data())
        XCTAssertEqual(page.status, 200)
        let html = String(decoding: page.body, as: UTF8.self)
        XCTAssertTrue(html.contains("My Voice"))
        XCTAssertTrue(html.contains("/file/v.sample.wav"))

        // GET /file/<name> returns the bytes with a sensible content type.
        let file = server.handle(method: "GET", path: "/file/v.sample.wav", body: Data())
        XCTAssertEqual(file.status, 200)
        XCTAssertEqual(file.body, wav)
        XCTAssertTrue(file.contentType.hasPrefix("audio/wav"))

        // An unknown file 404s.
        XCTAssertEqual(server.handle(method: "GET", path: "/file/nope.wav", body: Data()).status, 404)
        server.stop()
    }

    func testVoiceSampleModeServesItsPage() {
        let server = UploadServer()
        server.startVoiceSampleMode()
        XCTAssertTrue(server.voiceSampleMode)
        let page = server.handle(method: "GET", path: "/", body: Data())
        XCTAssertEqual(page.status, 200)
        let html = String(decoding: page.body, as: UTF8.self)
        XCTAssertTrue(html.contains("Voice Sample") || html.contains("voice sample") || html.contains("Send a Voice Sample"))
        server.stop()
    }

    // MARK: - UploadServer book-source mode (Phase B)

    func testBookSourceModeServesItsPage() {
        let server = UploadServer()
        server.startBookSourceMode()
        XCTAssertTrue(server.bookSourceMode)
        let page = server.handle(method: "GET", path: "/", body: Data())
        XCTAssertEqual(page.status, 200)
        let html = String(decoding: page.body, as: UTF8.self)
        // The page steers to .txt/.pdf and states the no-OCR caveat.
        XCTAssertTrue(html.contains(".txt") && html.contains(".pdf"))
        XCTAssertTrue(html.localizedCaseInsensitiveContains("OCR") || html.localizedCaseInsensitiveContains("selectable text"))
        server.stop()
    }

    // MARK: - UploadServer book-download mode (Phase B)

    func testBookDownloadModeServesBookCopyAndFiles() {
        let server = UploadServer()
        let wav = Data("RIFF----audio".utf8)
        let manifest = Data(#"{"schema":"readalong/1","title":"Generated Book"}"#.utf8)
        server.startDownloadMode(title: "Generated Book",
                                 files: ["ch0.wav": wav, "readalong.json": manifest], kind: .book)
        XCTAssertTrue(server.isDownloadMode)

        let page = server.handle(method: "GET", path: "/", body: Data())
        XCTAssertEqual(page.status, 200)
        let html = String(decoding: page.body, as: UTF8.self)
        XCTAssertTrue(html.contains("Generated Book"))
        XCTAssertTrue(html.localizedCaseInsensitiveContains("audiobook"))   // book-flavored copy
        XCTAssertTrue(html.contains("/file/readalong.json"))

        // The manifest + audio download with sensible content types.
        let m = server.handle(method: "GET", path: "/file/readalong.json", body: Data())
        XCTAssertEqual(m.status, 200)
        XCTAssertEqual(m.body, manifest)
        XCTAssertTrue(m.contentType.hasPrefix("application/json"))
        server.stop()
    }
}
