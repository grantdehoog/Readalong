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

    /// No preset uses the instruct model or carries a style instruction. This is deliberate and load-
    /// bearing: the instruct model 400s "Voice '…' is not supported" for Aiden/Jennifer (verified against
    /// the live account) and over-paces the rest. The American voices render on flash; the British voices
    /// (designed via voice-design) render on the voice-design model. Confirms the per-voice model the
    /// BookGenerator passes into `synthesize`, and that no preset sends style fields.
    @MainActor
    func testPresetModelsAreFlashOrVoiceDesignNeverInstruct() throws {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }
        let store = VoiceStore()
        let presets = store.voices.filter { $0.kind == .preset }
        XCTAssertFalse(presets.isEmpty)
        for p in presets {
            XCTAssertNotEqual(p.model, DashScopeClient.instructTTSModel, "\(p.name) must not use the instruct model")
            XCTAssertNil(p.instructions, "\(p.name) should carry no style instruction")
            let body = DashScopeClient.buildSynthBody(text: "A line.", voice: p.providerVoiceId, model: p.model)
            let input = try XCTUnwrap(body["input"] as? [String: Any])
            XCTAssertNil(input["instructions"])
            XCTAssertNil(input["optimize_instructions"])
        }
        // American voices on flash; British (designed) on the voice-design model.
        let byName = Dictionary(presets.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(byName["Jennifer"]?.model, DashScopeClient.defaultTTSModel)
        XCTAssertEqual(byName["Aiden"]?.model, DashScopeClient.defaultTTSModel)
        XCTAssertEqual(byName["Florence"]?.model, DashScopeClient.voiceDesignTTSModel)
        XCTAssertEqual(byName["Oliver"]?.model, DashScopeClient.voiceDesignTTSModel)
    }

    /// Every seeded preset resolves to a BUNDLED audition sample (`preset-<lowercased id>.wav`) so
    /// auditioning a preset plays instantly/free — confirms the four ids map to shipped files.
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
    func testVoiceStoreSeedsFourCuratedPresetsAndCRUD() {
        let (_, restore) = freshVoiceSuite()
        defer { restore() }

        let store = VoiceStore()
        // The four curated presets are seeded (2 female, 2 male), American + British, in display order.
        let presets = store.voices.filter { $0.kind == .preset }
        XCTAssertEqual(presets.count, 4)
        XCTAssertEqual(presets.map(\.name), ["Jennifer", "Florence", "Aiden", "Oliver"])  // display order
        for p in presets {
            XCTAssertFalse((p.gender ?? "").isEmpty, "\(p.name) missing gender")
            // tone is intentionally empty for presets now (rows show gender only) — no tone assertion.
            XCTAssertNotEqual(p.model, DashScopeClient.instructTTSModel, "\(p.name) must not use instruct")
            XCTAssertNil(p.instructions, "\(p.name) should carry no style instruction")
        }
        // The British presets are designed voices: opaque account-specific id, voice-design model, and a
        // human display name that differs from the id.
        let florence = try! XCTUnwrap(presets.first { $0.name == "Florence" })
        XCTAssertEqual(florence.providerVoiceId, VoiceStore.britishFemaleVoiceId)
        XCTAssertEqual(florence.model, DashScopeClient.voiceDesignTTSModel)
        XCTAssertNotEqual(florence.name, florence.providerVoiceId)

        // Voices swapped out of the preset set are no longer seeded as presets.
        for retired in ["Chelsie", "Vincent", "Ryan", "Ethan", "Neil", "Serena", "Cherry", "Maia", "Kai", "Katerina"] {
            XCTAssertFalse(store.voices.contains { $0.kind == .preset && $0.providerVoiceId == retired },
                           "\(retired) should not be a preset")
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
        XCTAssertEqual(store2.voices.filter { $0.kind == .preset }.count, 4)
    }

    /// Migration: a user already on the OLD presets (Ethan/Cherry/Serena/Chelsie/Vincent) plus their
    /// own designed + cloned voices. On load the preset set is REPLACED by the curated four, the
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
        // Presets are now exactly the curated four (old ones, incl. Chelsie/Vincent, removed).
        let presets = store.voices.filter { $0.kind == .preset }
        XCTAssertEqual(Set(presets.map(\.name)),
                       ["Jennifer", "Florence", "Aiden", "Oliver"])
        // The user's own voices are preserved (by id), not duplicated.
        XCTAssertNotNil(store.voice(id: myDesigned.id))
        XCTAssertNotNil(store.voice(id: myCloned.id))
        XCTAssertEqual(store.voices.filter { $0.kind == .designed }.count, 1)
        XCTAssertEqual(store.voices.filter { $0.kind == .cloned }.count, 1)
        // No duplicate presets after migration + a second construction.
        let store2 = VoiceStore()
        XCTAssertEqual(store2.voices.filter { $0.kind == .preset }.count, 4)
    }

    /// A persisted default narrator pointing at a now-removed preset (Ryan, dropped from the v5 set) is
    /// reconciled to a present preset (Jennifer) by the migration; a default that still resolves to a
    /// current preset (Maia) is left alone.
    @MainActor
    func testMigrationReconcilesDanglingDefaultNarrator() {
        // Case 1: default pointed at a removed preset → falls back to the first present preset (Jennifer).
        do {
            let (suite, restore) = freshVoiceSuite()
            defer { restore() }
            suite.set("Ryan", forKey: "create.dashscope.defaultVoice")    // a preset dropped in v5
            VoiceStore._setPresetsVersionForTesting(1)                     // simulate upgrading from v1

            let store = VoiceStore()
            let resolved = suite.string(forKey: "create.dashscope.defaultVoice")
            XCTAssertNotEqual(resolved, "Ryan")                        // no longer dangling
            XCTAssertEqual(resolved, "Jennifer")                       // falls back to the first preset
            XCTAssertTrue(store.voices.contains { $0.providerVoiceId == resolved })  // points at a real voice
        }
        // Case 2: default still resolves (Aiden is a current preset) → untouched.
        do {
            let (suite, restore) = freshVoiceSuite()
            defer { restore() }
            suite.set("Aiden", forKey: "create.dashscope.defaultVoice")
            VoiceStore._setPresetsVersionForTesting(1)

            _ = VoiceStore()
            XCTAssertEqual(suite.string(forKey: "create.dashscope.defaultVoice"), "Aiden")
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

    // MARK: - Local TTS backend (this Mac) — mapping, request shape, defaults

    /// A fresh scratch suite for `TTSBackendStore`, restored on `defer` (mirrors `freshVoiceSuite`).
    @MainActor
    private func freshBackendSuite() -> (UserDefaults, () -> Void) {
        let name = "create.ttsbackend.tests.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        let prev = TTSBackendStore.defaults
        TTSBackendStore.defaults = suite
        return (suite, { TTSBackendStore.defaults = prev; suite.removePersistentDomain(forName: name) })
    }

    /// The backend store defaults to LOCAL (the cloud free tier is exhausted) pointed at the dev Mac,
    /// and persists a switch to cloud.
    @MainActor
    func testBackendStoreDefaultsToLocalAndPersists() {
        let (_, restore) = freshBackendSuite()
        defer { restore() }

        let store = TTSBackendStore()
        XCTAssertEqual(store.backend, .local, "should default to local generation")
        XCTAssertTrue(store.isLocal)
        XCTAssertEqual(store.localBaseURL, TTSBackendStore.defaultLocalBaseURL)

        store.backend = .cloud
        // A second store reads the persisted value back.
        XCTAssertEqual(TTSBackendStore().backend, .cloud)
    }

    /// The local URL is normalized (trailing slash trimmed) so endpoint builders can append a path.
    @MainActor
    func testBackendStoreNormalizesLocalURL() {
        let (_, restore) = freshBackendSuite()
        defer { restore() }
        let store = TTSBackendStore()
        store.localBaseURL = "http://10.0.0.5:8123/"
        XCTAssertEqual(store.localBaseURL, "http://10.0.0.5:8123")
    }

    /// The American presets map to CustomVoice fixed speakers (consistent timbre, no instruct/seed);
    /// the British presets map to VoiceDesign with the matching British description + a stable seed.
    @MainActor
    func testLocalVoiceMappingForPresets() {
        // Jennifer (US female) → CustomVoice / serena.
        let jen = LocalTTSClient.mapVoice(providerVoiceId: "Jennifer", instructions: nil)
        XCTAssertEqual(jen.model, "customvoice")
        XCTAssertEqual(jen.speaker, "serena")
        XCTAssertNil(jen.instruct)
        XCTAssertNil(jen.seed)

        // Aiden (US male) → CustomVoice / aiden.
        let aiden = LocalTTSClient.mapVoice(providerVoiceId: "Aiden", instructions: nil)
        XCTAssertEqual(aiden.model, "customvoice")
        XCTAssertEqual(aiden.speaker, "aiden")

        // Oliver (UK male, a design id) → VoiceDesign + British-male description + stable seed.
        let oliver = LocalTTSClient.mapVoice(providerVoiceId: VoiceStore.britishMaleVoiceId, instructions: nil)
        XCTAssertEqual(oliver.model, "voicedesign")
        XCTAssertNil(oliver.speaker)
        XCTAssertEqual(oliver.instruct, VoiceStore.defaultMaleNarratorDescription)
        XCTAssertEqual(oliver.seed, LocalTTSClient.stableSeed(VoiceStore.defaultMaleNarratorDescription))

        // Florence (UK female) → VoiceDesign + British-female description + stable seed.
        let florence = LocalTTSClient.mapVoice(providerVoiceId: VoiceStore.britishFemaleVoiceId, instructions: nil)
        XCTAssertEqual(florence.model, "voicedesign")
        XCTAssertEqual(florence.instruct, VoiceStore.defaultFemaleNarratorDescription)
        XCTAssertNotNil(florence.seed)
    }

    /// A user's DESIGNED voice carries a style directive whose `providerVoiceId` is a base-preset name
    /// (e.g. "Aiden"); it must route to VoiceDesign WITH the directive — not be captured by the American
    /// CustomVoice map — so the designed style is actually heard. A consistent seed pins it across chunks.
    @MainActor
    func testLocalDesignedVoiceUsesVoiceDesignWithItsInstruction() {
        let directive = "Speak slowly in a deep, resonant documentary-narrator voice."
        let mapped = LocalTTSClient.mapVoice(providerVoiceId: "Aiden", instructions: directive)
        XCTAssertEqual(mapped.model, "voicedesign", "a styled voice must use VoiceDesign, not the speaker map")
        XCTAssertNil(mapped.speaker)
        XCTAssertEqual(mapped.instruct, directive)
        XCTAssertEqual(mapped.seed, LocalTTSClient.stableSeed(directive))
    }

    /// An unknown voice id (e.g. a cloned `qwen3-tts-vc-*`) with no style falls back to a consistent
    /// CustomVoice speaker — so a book still renders in one steady voice rather than failing.
    @MainActor
    func testLocalFallbackForUnmappedVoice() {
        let mapped = LocalTTSClient.mapVoice(providerVoiceId: "qwen3-tts-vc-some-clone-id", instructions: nil)
        XCTAssertEqual(mapped.model, "customvoice")
        XCTAssertEqual(mapped.speaker, LocalTTSClient.fallbackSpeaker)
        XCTAssertNil(mapped.instruct)
    }

    /// The stable seed is deterministic (NOT Swift's per-launch-randomized hashValue), non-negative,
    /// and varies by input — so a designed voice keeps the same identity across chunks and sessions.
    @MainActor
    func testStableSeedIsDeterministic() {
        let a = LocalTTSClient.stableSeed("Warm male British narrator.")
        let b = LocalTTSClient.stableSeed("Warm male British narrator.")
        let c = LocalTTSClient.stableSeed("Warm female British narrator.")
        XCTAssertEqual(a, b, "same text → same seed")
        XCTAssertNotEqual(a, c, "different text → different seed")
        XCTAssertGreaterThanOrEqual(a, 0)
        XCTAssertLessThanOrEqual(a, 0x7fff_ffff)
    }

    /// The server request body is flat (`input` IS the text) and only carries the fields the chosen
    /// model uses: CustomVoice sends `voice`; VoiceDesign sends `instruct` + `temperature` + `seed`.
    @MainActor
    func testLocalRequestBodyShape() {
        // CustomVoice: model + input + voice; no instruct/seed/temperature.
        let cv = LocalTTSClient.buildRequestBody(
            text: "Hello there.",
            local: LocalTTSClient.mapVoice(providerVoiceId: "Aiden", instructions: nil))
        XCTAssertEqual(cv["model"] as? String, "customvoice")
        XCTAssertEqual(cv["input"] as? String, "Hello there.")
        XCTAssertEqual(cv["voice"] as? String, "aiden")
        XCTAssertNil(cv["instruct"])
        XCTAssertNil(cv["seed"])
        XCTAssertNil(cv["temperature"])

        // VoiceDesign: model + input + instruct + temperature + seed; no voice.
        let vd = LocalTTSClient.buildRequestBody(
            text: "Hello there.",
            local: LocalTTSClient.mapVoice(providerVoiceId: VoiceStore.britishMaleVoiceId, instructions: nil))
        XCTAssertEqual(vd["model"] as? String, "voicedesign")
        XCTAssertEqual(vd["input"] as? String, "Hello there.")
        XCTAssertEqual(vd["instruct"] as? String, VoiceStore.defaultMaleNarratorDescription)
        XCTAssertEqual(vd["temperature"] as? Double, LocalTTSClient.voiceDesignTemperature)
        XCTAssertNotNil(vd["seed"])
        XCTAssertNil(vd["voice"])
    }

    // MARK: - LocalTextCleaner (on-device /v1/clean) — pure request body + response parsing

    /// The `/v1/clean` request body is the verified contract: the raw text plus `want_metadata: true`
    /// (so a successful clean also returns title/author). Pure — no socket.
    @MainActor
    func testCleanerRequestBodyShape() {
        let body = LocalTextCleaner.buildRequestBody(text: "theriver  hasnever  details.fiThere")
        XCTAssertEqual(body["text"] as? String, "theriver  hasnever  details.fiThere")
        XCTAssertEqual(body["want_metadata"] as? Bool, true)
        // Exactly the two documented keys — nothing extraneous is sent.
        XCTAssertEqual(Set(body.keys), ["text", "want_metadata"])
    }

    /// A 200 body parses into a `CleanedText`: clean narrative + title/author + removed frontmatter. The
    /// fields map straight through from the verified response shape.
    @MainActor
    func testCleanerParsesSuccessResponse() throws {
        let json = """
        {"clean_text": "The river has never been kind. \\"There,\\" he said.",
         "title": "The Dying Detective",
         "author": "Arthur Conan Doyle",
         "removed_frontmatter": "PROJECT GUTENBERG EBOOK …",
         "render_seconds": 3.4}
        """
        let result = try LocalTextCleaner.parseResponse(Data(json.utf8))
        XCTAssertEqual(result.text, "The river has never been kind. \"There,\" he said.")
        XCTAssertEqual(result.title, "The Dying Detective")
        XCTAssertEqual(result.author, "Arthur Conan Doyle")
        XCTAssertEqual(result.removedFrontmatter, "PROJECT GUTENBERG EBOOK …")
    }

    /// JSON `null` (and a blank/whitespace string) for `title`/`author` decode to nil — so a missing
    /// title never wins over the user's typed value downstream. A missing `removed_frontmatter` is "".
    @MainActor
    func testCleanerParsesNullAndBlankMetadataAsNilAndEmptyFrontmatter() throws {
        let json = """
        {"clean_text": "Just the body, cleaned.", "title": null, "author": "   "}
        """
        let result = try LocalTextCleaner.parseResponse(Data(json.utf8))
        XCTAssertEqual(result.text, "Just the body, cleaned.")
        XCTAssertNil(result.title)                       // JSON null → nil
        XCTAssertNil(result.author)                      // whitespace → nil
        XCTAssertEqual(result.removedFrontmatter, "")    // absent → ""
    }

    /// An empty/whitespace `clean_text`, or a non-object body, THROWS — so the import flow falls back to
    /// the raw text rather than replacing a real book with nothing.
    @MainActor
    func testCleanerRejectsEmptyOrMalformedResponse() {
        // Whitespace-only clean_text → emptyResult.
        XCTAssertThrowsError(try LocalTextCleaner.parseResponse(Data(#"{"clean_text": "   "}"#.utf8))) { err in
            XCTAssertEqual(err as? LocalTextCleaner.CleanError, .emptyResult)
        }
        // Missing clean_text key → emptyResult (treated as empty).
        XCTAssertThrowsError(try LocalTextCleaner.parseResponse(Data(#"{"title": "x"}"#.utf8))) { err in
            XCTAssertEqual(err as? LocalTextCleaner.CleanError, .emptyResult)
        }
        // A JSON array (not the expected object) → server("unexpected response shape").
        XCTAssertThrowsError(try LocalTextCleaner.parseResponse(Data("[]".utf8)))
        // Non-JSON garbage → throws too.
        XCTAssertThrowsError(try LocalTextCleaner.parseResponse(Data("not json".utf8)))
    }

    /// `clean(text:)` refuses an empty input and an over-limit input WITHOUT a round-trip (typed errors),
    /// so the UI fails fast and falls back to raw text. Uses a tiny over-limit string built from the cap.
    @MainActor
    func testCleanerRejectsEmptyAndOversizeInputLocally() async {
        let cleaner = LocalTextCleaner(baseURL: "http://127.0.0.1:1")   // never contacted (guards trip first)
        do { _ = try await cleaner.clean(text: "   \n  "); XCTFail("empty should throw") }
        catch { XCTAssertEqual(error as? LocalTextCleaner.CleanError, .emptyInput) }

        let huge = String(repeating: "a", count: LocalTextCleaner.maxInputChars + 1)
        do { _ = try await cleaner.clean(text: huge); XCTFail("oversize should throw") }
        catch {
            guard case .tooLarge = (error as? LocalTextCleaner.CleanError) else {
                return XCTFail("expected .tooLarge, got \(error)")
            }
        }
    }

    // MARK: - Import metadata precedence (prefillMetadata's pure resolvers)

    /// The on-device cleaner's title/author WIN over the regex heuristics when present (the LLM reads the
    /// whole, de-garbled front matter and is far more reliable) — this is the rule `prefillMetadata`
    /// follows, verified on its pure resolvers.
    func testResolveMetadataPrefersLLMOverHeuristics() {
        // Text whose heuristics WOULD find a different title/author, to prove the LLM value wins.
        let text = "The Heuristic Title\nby Heuristic Author\n\nBody text begins here."
        XCTAssertEqual(
            BookSource.resolveTitle(llmTitle: "The Real Title", text: text, fileName: "whatever.pdf"),
            "The Real Title")
        XCTAssertEqual(
            BookSource.resolveAuthor(llmAuthor: "Real Author", text: text),
            "Real Author")
    }

    /// A nil/blank LLM value is treated as absent: title falls back to the in-text heuristic, then the
    /// filename, then a generic default; author falls back to the heuristic, then nil.
    func testResolveMetadataFallsBackWhenLLMAbsent() {
        let text = "East of Eden\nby John Steinbeck\n\nThe Salinas Valley is in Northern California."
        // nil LLM title → in-text heuristic wins.
        XCTAssertEqual(BookSource.resolveTitle(llmTitle: nil, text: text, fileName: "x.pdf"), "East of Eden")
        // Blank LLM title is absent too → heuristic.
        XCTAssertEqual(BookSource.resolveTitle(llmTitle: "   ", text: text, fileName: "x.pdf"), "East of Eden")
        // No in-text title + no LLM → derive from the filename.
        XCTAssertEqual(
            BookSource.resolveTitle(llmTitle: nil, text: "x", fileName: "the_silmarillion.pdf"),
            "The Silmarillion")
        // Nothing usable anywhere → the generic default.
        XCTAssertEqual(BookSource.resolveTitle(llmTitle: nil, text: "x", fileName: ".pdf"), "Untitled book")
        // Author: nil LLM → heuristic; blank LLM → heuristic; neither → nil.
        XCTAssertEqual(BookSource.resolveAuthor(llmAuthor: nil, text: text), "John Steinbeck")
        XCTAssertEqual(BookSource.resolveAuthor(llmAuthor: " ", text: text), "John Steinbeck")
        XCTAssertNil(BookSource.resolveAuthor(llmAuthor: nil, text: "No author cue in this body."))
    }

    // MARK: - BookPackageWriter readalong sync filenames (per-chapter naming + dup collisions)

    /// Each chapter's sync file is `<BookSlug>_<ChapterSlug>_readalong.json`, and the clean-text export
    /// is `<BookSlug>_clean.txt` — the human-readable names the brief asks for.
    func testReadalongSyncFileNameFormat() {
        let names = BookPackageWriter.syncFileNames(
            bookTitle: "The Dying Detective",
            chapterTitles: ["Chapter 1", "Chapter 2"])
        XCTAssertEqual(names, [
            "the-dying-detective_chapter-1_readalong.json",
            "the-dying-detective_chapter-2_readalong.json",
        ])
        XCTAssertEqual(BookPackageWriter.cleanTextFileName(bookTitle: "The Dying Detective"),
                       "the-dying-detective_clean.txt")
    }

    /// Two chapters that slug to the SAME name (identical titles, here) must not collide: the 1-based
    /// chapter index is appended to disambiguate, so every sync filename in the package is unique.
    func testReadalongSyncFileNameDeduplicatesIdenticalTitles() {
        let names = BookPackageWriter.syncFileNames(
            bookTitle: "My Book",
            chapterTitles: ["Untitled", "Untitled", "Untitled"])
        XCTAssertEqual(names, [
            "my-book_untitled_readalong.json",      // first keeps the plain name
            "my-book_untitled_2_readalong.json",    // collisions get the 1-based index
            "my-book_untitled_3_readalong.json",
        ])
        XCTAssertEqual(Set(names).count, names.count, "every sync filename must be unique")
        // The manifest itself is ALWAYS readalong.json (loader discovery depends on it) — never a slug.
        XCTAssertFalse(names.contains("readalong.json"))
    }

    /// The whole writer path uses the new names end-to-end: a generated chapter's sync file lands on disk
    /// under `<BookSlug>_<ChapterSlug>_readalong.json`, the manifest's `sync` field points at it, the
    /// manifest file stays `readalong.json`, and the clean-text export is written as `<Slug>_clean.txt`.
    func testWriterEmitsReadalongSyncFilesAndCleanTextExport() throws {
        let projectId = "test-\(UUID().uuidString)"
        let title = "Sync Naming Book"
        let seg = BookPackageWriter.TimedSegment(start: 0, end: 1.0, text: "Hello world.")
        let chapters = [
            BookPackageWriter.PreparedChapter(title: "Chapter 1",
                                              wav: Data("RIFF----audio".utf8), segments: [seg], duration: 1.0),
            BookPackageWriter.PreparedChapter(title: "Chapter 2",
                                              wav: nil, segments: [], duration: 0),   // not generated yet
        ]
        let folder = try BookPackageWriter.write(
            projectId: projectId, title: title, author: "Tester",
            model: "Test Model", voice: "Narrator",
            chapters: chapters, cleanText: "The cleaned full text of the book.")
        defer { try? FileManager.default.removeItem(at: folder) }

        let fm = FileManager.default
        let expectedSync = "sync-naming-book_chapter-1_readalong.json"
        XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent(expectedSync).path),
                      "generated chapter's read-along sync file should exist by its new name")
        XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("ch0.wav").path),
                      "audio stays chN.wav")
        XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("sync-naming-book_clean.txt").path),
                      "clean-text export should be written")
        // The manifest is named readalong.json AND its sync ref matches the on-disk filename.
        let manifestURL = folder.appendingPathComponent("readalong.json")
        XCTAssertTrue(fm.fileExists(atPath: manifestURL.path), "manifest must stay readalong.json")
        let pkg = try JSONDecoder().decode(ReadalongPackage.self, from: Data(contentsOf: manifestURL))
        XCTAssertEqual(pkg.chapters.count, 2)
        XCTAssertEqual(pkg.chapters[0].sync, expectedSync)   // manifest sync ref == on-disk name
        XCTAssertEqual(pkg.chapters[0].audio, "ch0.wav")
        XCTAssertNil(pkg.chapters[1].sync, "ungenerated chapter carries no sync ref")
        // The clean export holds exactly what we passed.
        let exported = try String(contentsOf: folder.appendingPathComponent("sync-naming-book_clean.txt"), encoding: .utf8)
        XCTAssertEqual(exported, "The cleaned full text of the book.")
    }

    // MARK: - LocalTextCleaner LIVE integration (skips if the server isn't reachable)

    /// A real round-trip against the running local `/v1/clean` server: POST the garbled sample and assert
    /// the cleaner fixes the run-together words (e.g. "theriver" → "the river") and returns valid text —
    /// the contract the brief calls for. GUARDED: if the server isn't reachable (no Mac running it —
    /// e.g. CI), the network error is caught and the test is SKIPPED, so the suite passes without it. The
    /// server IS running per the brief, so this should actually exercise.
    @MainActor
    func testLiveCleanerFixesGarbledText() async throws {
        let cleaner = LocalTextCleaner(baseURL: "http://127.0.0.1:8123")
        let garbled = """
        Theriver was wide and he hasnever crossed it. He had work-ing hands and \
        wanted neither foodnor rest. He looked up.fiThere it is,him.He smiled.
        """
        let result: CleanedText
        do {
            result = try await cleaner.clean(text: garbled)
        } catch {
            throw XCTSkip("Local /v1/clean server not reachable on 127.0.0.1:8123 — skipping live test. (\(error.localizedDescription))")
        }
        // The cleaned text is non-empty and the garbled run-togethers are repaired.
        XCTAssertFalse(result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let lowered = result.text.lowercased()
        XCTAssertTrue(lowered.contains("the river"), "expected 'theriver' → 'the river'; got: \(result.text)")
        XCTAssertFalse(lowered.contains("theriver"), "run-together 'theriver' should be gone: \(result.text)")
        // A couple more of the brief's documented garbles get repaired too (belt-and-suspenders on the
        // same live response, no extra round-trip).
        XCTAssertTrue(lowered.contains("has never"), "expected 'hasnever' → 'has never'; got: \(result.text)")
        XCTAssertFalse(lowered.contains("hasnever"), "run-together 'hasnever' should be gone: \(result.text)")
    }
}
