import Foundation
import Observation

// MARK: - TTSEngine seam

/// "Turn text into WAV bytes in a chosen voice" — the single capability the book generator and the
/// Voice Lab need. Abstracting it lets the app synthesize against EITHER backend without caring which:
///   * `DashScopeClient` — the cloud (Alibaba DashScope), billed per character, BYO-key.
///   * `LocalTTSClient`  — a local MLX server on the user's own Mac (free, private, offline), the
///     default now that the cloud free tier is exhausted.
///
/// Both already share the exact signature the generator called, so adopting the protocol was a
/// one-line conformance for the cloud client (see the extension at the bottom of `DashScopeClient`'s
/// file is unnecessary — it's declared here).
@MainActor
protocol TTSEngine {
    /// Synthesize `text` in `voice` and return canonical 24kHz/16-bit/mono WAV bytes.
    ///
    /// `voice`/`model`/`instructions` are the provider-agnostic descriptors the app already carries on
    /// a `Voice` (a DashScope voice id, its synthesis model, and an optional style directive). The cloud
    /// engine sends them to DashScope verbatim; the local engine MAPS them onto its own MLX models
    /// (CustomVoice speakers / VoiceDesign descriptions) — see `LocalTTSClient.mapVoice`.
    func synthesize(text: String, voice: String, model: String?, instructions: String?) async throws -> Data
}

// `DashScopeClient.synthesize(text:voice:model:instructions:)` matches the requirement exactly, so the
// cloud path conforms for free.
extension DashScopeClient: TTSEngine {}

// MARK: - Backend selection

/// Which TTS backend the app generates against. Persisted by `TTSBackendStore`.
enum TTSBackend: String, CaseIterable, Codable, Identifiable {
    /// The user's own Mac running `scripts/tts_server.py` over the LAN — free, private, no quotas.
    /// The default: the cloud free tier is used up, so the app should generate locally unless the user
    /// deliberately switches back to the billed cloud.
    case local
    /// DashScope (Alibaba Cloud), billed per character against the user's own key. Kept intact so a
    /// user with credits (or who wants the hosted voices) can switch back.
    case cloud

    var id: String { rawValue }
    var label: String {
        switch self {
        case .local: return String(localized: "This Mac (local)")
        case .cloud: return String(localized: "Cloud (DashScope)")
        }
    }
}

/// Persists the chosen TTS backend + the local server URL, and builds the matching `TTSEngine`.
///
/// Defaults to **local** pointed at the Mac this app was set up against, so book generation is free
/// out of the box. The cloud path (`DashScopeClient` + `ApiKeyStore`) is untouched — flip `backend`
/// to `.cloud` to use it. `@MainActor @Observable` so the Create UI binds to `backend`/`localBaseURL`
/// directly and re-renders on a switch.
@MainActor
@Observable
final class TTSBackendStore {
    /// Backing store override hook (so tests can use a scratch suite, mirroring `VoiceStore.defaults`).
    static var defaults: UserDefaults = .standard

    private static let backendKey = "create.tts.backend"
    private static let localURLKey = "create.tts.localBaseURL"

    /// The Mac the app was set up against — discovered as the dev machine's LAN address. http:// on the
    /// local network is permitted by `NSAllowsLocalNetworking` (already in Info.plist). The user can
    /// change this in the backend card (e.g. if the Mac's IP changes); it persists in UserDefaults.
    static let defaultLocalBaseURL = "http://192.168.4.216:8123"

    /// The active backend. Defaults to `.local` (see the type doc). Persisted on change.
    var backend: TTSBackend {
        didSet { Self.defaults.set(backend.rawValue, forKey: Self.backendKey) }
    }

    /// Base URL of the local MLX server (`http://<mac-ip>:<port>`), no trailing slash. Persisted on
    /// change; normalized (trailing slash trimmed) so endpoint builders can append a leading-slash path.
    var localBaseURL: String {
        didSet {
            let cleaned = Self.normalizedBase(localBaseURL)
            if cleaned != localBaseURL { localBaseURL = cleaned; return }   // re-entrant write, then stop
            Self.defaults.set(cleaned, forKey: Self.localURLKey)
        }
    }

    init() {
        let d = Self.defaults
        self.backend = TTSBackend(rawValue: d.string(forKey: Self.backendKey) ?? "") ?? .local
        self.localBaseURL = Self.normalizedBase(d.string(forKey: Self.localURLKey) ?? Self.defaultLocalBaseURL)
    }

    /// True when the active backend is local — used by the UI to relax the "needs an API key" gates
    /// (local generation needs no key).
    var isLocal: Bool { backend == .local }

    /// Build the engine for the active backend. The cloud engine needs the key store; the local one
    /// needs only the URL.
    func makeEngine(apiKeys: ApiKeyStore) -> any TTSEngine {
        switch backend {
        case .local: return LocalTTSClient(baseURL: localBaseURL)
        case .cloud: return DashScopeClient(store: apiKeys)
        }
    }

    /// A `LocalTTSClient` for the configured URL (for health checks / auditions regardless of the
    /// active backend).
    func makeLocalClient() -> LocalTTSClient { LocalTTSClient(baseURL: localBaseURL) }

    /// A `LocalTextCleaner` for the configured local server URL — the on-device LLM that repairs
    /// PDF-extraction garbage and strips frontmatter at import (`POST /v1/clean`). Only meaningful on
    /// the local backend (the cloud path has no such endpoint), so callers gate on `isLocal`.
    func makeTextCleaner() -> LocalTextCleaner { LocalTextCleaner(baseURL: localBaseURL) }

    private static func normalizedBase(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}

// MARK: - Local MLX TTS client

/// Async client for the local MLX server (`scripts/tts_server.py`) running on the user's Mac.
///
/// The server exposes `POST /v1/audio/speech {model, input, voice?, instruct?, seed?, temperature?}`
/// → WAV bytes, and `GET /health`. Unlike DashScope, `input` is the text itself (a flat body, not a
/// nested object), and `model` is a friendly key (`customvoice`/`voicedesign`/`clone06`).
///
/// The app's voices are DashScope-shaped (a hosted voice id + model + optional style), which mean
/// nothing locally — so `mapVoice` translates them onto the local models (verified on this Mac):
///   * the American presets (Jennifer, Aiden) → **CustomVoice** fixed speakers (`serena`, `aiden`):
///     a stored speaker embedding, so the timbre is identical across every chunk of a book.
///   * the British presets (Florence, Oliver) and any user-**designed** voice → **VoiceDesign**, which
///     mints a voice from a free-text description. VoiceDesign re-designs per call and would otherwise
///     drift between chunks, so we pin it with a stable per-voice `seed` (derived from the description)
///     — every chunk designs the SAME voice. (Verified: same description+seed → byte-identical audio.)
///   * anything else (a cloned voice id, an unknown id) → a consistent CustomVoice speaker fallback.
///     True local cloning (CustomVoice/Base + the reference WAV) is a later phase — the reference audio
///     lives on the Apple TV, not the Mac, so it can't be passed to the server yet.
///
/// `@MainActor` to match the protocol (and the cloud client); the network work is off-thread inside
/// `URLSession`'s async API, so the main actor is never blocked.
@MainActor
final class LocalTTSClient: TTSEngine {

    /// CustomVoice speakers available on the local model (`talker_config.spk_id`):
    /// aiden, dylan, eric, ono_anna, ryan, serena, sohee, uncle_fu, vivian. We map the two American
    /// presets to a clean male/female pair (verified to render naturally; `ryan` was skipped — it
    /// produced runaway-length audio on test). Keyed by the preset's DashScope `providerVoiceId`.
    static let americanSpeakerMap: [String: String] = [
        "Jennifer": "serena",   // US female
        "Aiden": "aiden",       // US male
    ]

    /// Fallback CustomVoice speaker for a voice we can't map (a cloned id, or any unknown id with no
    /// style directive). A fixed speaker keeps it at least consistent across chunks.
    static let fallbackSpeaker = "aiden"

    /// A modest sampling temperature for VoiceDesign — steady enough that the designed voice stays
    /// faithful to its description, without sounding flat. CustomVoice ignores it (fixed speaker).
    static let voiceDesignTemperature = 0.7

    let baseURL: String
    private let session: URLSession

    init(baseURL: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    // MARK: Errors

    enum LocalTTSError: LocalizedError {
        case badEndpoint
        case network(String)
        case httpStatus(Int, String)
        case server(String)
        case emptyAudio

        var errorDescription: String? {
            switch self {
            case .badEndpoint:
                return "The local server URL looks invalid. Check it in the Generation backend card."
            case .network(let m):
                return "Couldn't reach your Mac's TTS server: \(m). Make sure it's running (uv run python scripts/tts_server.py --host 0.0.0.0) and on the same Wi-Fi."
            case .httpStatus(let code, let m):
                return "Local server error (HTTP \(code)): \(m)"
            case .server(let m):
                return "Local server couldn't generate audio: \(m)"
            case .emptyAudio:
                return "Local server returned no audio. Try again or a different voice."
            }
        }

        /// Terminal = retrying won't help (bad URL). Everything else (network blip, 5xx, empty) is
        /// transient — the generator's resilience loop re-issues the call. A reachable-but-erroring
        /// server (`.server`) is treated as transient so a momentary model hiccup is retried.
        var isTerminal: Bool {
            switch self {
            case .badEndpoint: return true
            case .network, .httpStatus, .server, .emptyAudio: return false
            }
        }
    }

    // MARK: Voice mapping

    /// The resolved local synthesis parameters for a voice.
    struct LocalVoice: Equatable {
        var model: String          // friendly server key: "customvoice" / "voicedesign"
        var speaker: String?       // CustomVoice fixed speaker (nil for VoiceDesign)
        var instruct: String?      // VoiceDesign description (nil for CustomVoice)
        var seed: Int?             // stable seed pinning a VoiceDesign voice across chunks
    }

    /// Map a DashScope-shaped voice (`providerVoiceId` + optional style `instructions`) onto the local
    /// model + parameters. Pure + `static` so it's unit-testable without a socket. Order matters:
    ///   1. British presets (known design ids) → VoiceDesign with the matching British description.
    ///   2. A designed voice carries a style `instructions` → VoiceDesign with it.  (Checked before the
    ///      American map because a designed voice's `providerVoiceId` is a base preset name like "Aiden".)
    ///   3. American presets → CustomVoice fixed speaker.
    ///   4. Fallback → a consistent CustomVoice speaker.
    static func mapVoice(providerVoiceId: String, instructions: String?) -> LocalVoice {
        if providerVoiceId == VoiceStore.britishMaleVoiceId {
            let d = VoiceStore.defaultMaleNarratorDescription
            return LocalVoice(model: "voicedesign", speaker: nil, instruct: d, seed: stableSeed(d))
        }
        if providerVoiceId == VoiceStore.britishFemaleVoiceId {
            let d = VoiceStore.defaultFemaleNarratorDescription
            return LocalVoice(model: "voicedesign", speaker: nil, instruct: d, seed: stableSeed(d))
        }
        let style = instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let style, !style.isEmpty {
            return LocalVoice(model: "voicedesign", speaker: nil, instruct: style, seed: stableSeed(style))
        }
        if let speaker = americanSpeakerMap[providerVoiceId] {
            return LocalVoice(model: "customvoice", speaker: speaker, instruct: nil, seed: nil)
        }
        return LocalVoice(model: "customvoice", speaker: fallbackSpeaker, instruct: nil, seed: nil)
    }

    /// A small, DETERMINISTIC, process-stable seed from a string (FNV-1a 32-bit, masked positive).
    /// NOT `String.hashValue` — Swift randomizes that per launch, which would re-randomize a designed
    /// voice every session. Same description → same seed → same designed voice, forever.
    static func stableSeed(_ s: String) -> Int {
        var hash: UInt32 = 2166136261
        for byte in s.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return Int(hash & 0x7fff_ffff)
    }

    // MARK: Synthesis

    /// Per-request timeout. Local renders are a few seconds; a long chunk on the bigger model can take
    /// longer, and the first request after a cold start also pays the model load — so keep it generous.
    /// There's no metering here (it's the user's own Mac), so a roomy timeout just avoids false failures.
    private static let timeout: TimeInterval = 180

    func synthesize(text: String, voice: String, model: String?, instructions: String?) async throws -> Data {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw LocalTTSError.server("empty input text") }
        guard let url = speechURL else { throw LocalTTSError.badEndpoint }

        let local = Self.mapVoice(providerVoiceId: voice, instructions: instructions)
        let body = Self.buildRequestBody(text: clean, local: local)
        let payload = try JSONSerialization.data(withJSONObject: body)

        var request = URLRequest(url: url, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw LocalTTSError.network("no HTTP response")
            }
            if http.statusCode == 200 {
                guard !data.isEmpty else { throw LocalTTSError.emptyAudio }
                return data
            }
            // The server reports errors as {"error": "..."} — surface it.
            throw LocalTTSError.httpStatus(http.statusCode, Self.serverMessage(from: data))
        } catch let e as LocalTTSError {
            throw e
        } catch is CancellationError {
            throw CancellationError()   // propagate cancellation (don't mask it as a retryable network error)
        } catch {
            throw LocalTTSError.network(error.localizedDescription)
        }
    }

    /// Build the flat server request body. Pure (no I/O) so it's unit-testable. Only sends the fields
    /// the chosen model uses: a CustomVoice request carries `voice` (the speaker); a VoiceDesign request
    /// carries `instruct` + `seed` (+ a steady `temperature`).
    static func buildRequestBody(text: String, local: LocalVoice) -> [String: Any] {
        var body: [String: Any] = ["model": local.model, "input": text]
        if let speaker = local.speaker { body["voice"] = speaker }
        if let instruct = local.instruct {
            body["instruct"] = instruct
            body["temperature"] = voiceDesignTemperature
        }
        if let seed = local.seed { body["seed"] = seed }
        return body
    }

    // MARK: Health / connectivity (for "Test connection")

    /// Result of a `/health` probe — the server is reachable, and which models it has resident.
    struct Health: Equatable {
        var ok: Bool
        var loaded: [String]   // local snapshot paths currently resident
    }

    /// Hit `GET /health`. Cheap, free, and proves the Mac is reachable on the LAN and the server is up
    /// — used by the backend card's "Test connection" button. Throws a typed error otherwise.
    func health() async throws -> Health {
        guard let url = healthURL else { throw LocalTTSError.badEndpoint }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw LocalTTSError.network("no HTTP response") }
            guard http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LocalTTSError.httpStatus(http.statusCode, Self.serverMessage(from: data))
            }
            let ok = (obj["ok"] as? Bool) ?? false
            let loaded = (obj["loaded"] as? [String]) ?? []
            return Health(ok: ok, loaded: loaded)
        } catch let e as LocalTTSError {
            throw e
        } catch {
            throw LocalTTSError.network(error.localizedDescription)
        }
    }

    /// A tiny one-word synth, proving the full render path works end-to-end (not just reachability).
    /// Returns the produced WAV byte count. Free (it's the user's Mac).
    @discardableResult
    func testConnection(voice: String) async throws -> Int {
        let wav = try await synthesize(text: "Hello.", voice: voice, model: nil, instructions: nil)
        guard !wav.isEmpty else { throw LocalTTSError.emptyAudio }
        return wav.count
    }

    // MARK: Endpoints

    private var speechURL: URL? { URL(string: baseURL + "/v1/audio/speech") }
    private var healthURL: URL? { URL(string: baseURL + "/health") }

    /// Pull a human message out of a server error body (`{"error": "..."}`), else a short raw snippet.
    private static func serverMessage(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let msg = obj["error"] as? String, !msg.isEmpty {
            return msg
        }
        return String(String(decoding: data, as: UTF8.self).prefix(200))
    }
}

// MARK: - Local text cleaner (on-device LLM)

/// The cleaned narrative produced by the local cleaner, plus the metadata it lifted out.
///
/// `text` is the repaired narrative (frontmatter removed; wording/spelling preserved). `title`/`author`
/// are the book's title/author when the LLM could read them off the front matter (else nil).
/// `removedFrontmatter` is the leading boilerplate that was stripped (Project Gutenberg headers,
/// disclaimers, a title page) — kept so it can be surfaced/exported, "" when nothing was removed.
struct CleanedText: Equatable {
    var text: String
    var title: String?
    var author: String?
    var removedFrontmatter: String
}

/// Async client for the local server's text-repair endpoint (`POST /v1/clean` on `scripts/tts_server.py`,
/// the same Mac that serves TTS).
///
/// **Why this exists:** PDFs are extracted with CoreGraphics on tvOS (PDFKit is unavailable there), which
/// produces garbage that drives BOTH the audio and the on-screen sync text — run-together words
/// ("theriver", "hasnever"), broken hyphenation ("work-ing"), and ligature glyphs standing in for dropped
/// quotes ("details.fiThere") — plus Project Gutenberg frontmatter/disclaimers leaking into the body. The
/// on-device LLM repairs all of that and strips the boilerplate, so cleaning at IMPORT means chapters,
/// chunks, sync, AND audio all use the clean text.
///
/// **Contract (verified live):** `POST {baseURL}/v1/clean` with `{"text": <raw>, "want_metadata": true}`
/// → 200 `{"clean_text", "title"?, "author"?, "removed_frontmatter", "render_seconds"}`. Errors are non-200
/// with `{"error": "..."}` (400 empty/bad-json, 413 oversize >2,000,000 chars, 500 inference). No auth.
///
/// `@MainActor` to match the other local clients; the network work is off-thread inside `URLSession`'s
/// async API, so the main actor is never blocked. The request-body and response-parse helpers are pure +
/// `static` so they're unit-testable without a socket (mirroring `LocalTTSClient`).
@MainActor
final class LocalTextCleaner {

    /// The server's hard input ceiling (chars) — it rejects anything larger with 413. Surfaced so the
    /// app can refuse a too-big book up front rather than waiting on a round-trip to fail.
    static let maxInputChars = 2_000_000

    let baseURL: String
    private let session: URLSession

    init(baseURL: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    // MARK: Errors

    /// Typed errors mirroring `LocalTTSClient.LocalTTSError` — the cleaner shares the local server's
    /// failure modes (a bad URL, an unreachable Mac, an HTTP/inference error, an empty/oversize input).
    /// Every case is non-fatal at the call site: the import flow CATCHES these and falls back to the raw
    /// extracted text, so cleaning being unavailable never blocks book creation. `Equatable` so tests
    /// can assert the exact case.
    enum CleanError: LocalizedError, Equatable {
        case badEndpoint
        case emptyInput
        case tooLarge(Int)
        case network(String)
        case httpStatus(Int, String)
        case server(String)
        case emptyResult

        var errorDescription: String? {
            switch self {
            case .badEndpoint:
                return "The local server URL looks invalid. Check it in the Generation backend card."
            case .emptyInput:
                return "There's no text to clean."
            case .tooLarge(let n):
                return "This text is too large to clean on-device (\(n) characters; the limit is \(LocalTextCleaner.maxInputChars))."
            case .network(let m):
                return "Couldn't reach your Mac's text cleaner: \(m). Make sure the server is running (uv run python scripts/tts_server.py --host 0.0.0.0) and on the same Wi-Fi."
            case .httpStatus(let code, let m):
                return "Local cleaner error (HTTP \(code)): \(m)"
            case .server(let m):
                return "Local cleaner couldn't process the text: \(m)"
            case .emptyResult:
                return "The cleaner returned no text."
            }
        }
    }

    // MARK: Cleaning

    /// Per-request timeout. Cleaning a short story takes a few seconds, but a long book windows + batches
    /// internally on the server and can take MINUTES — so the timeout is very generous (10 min). It's the
    /// user's own Mac (no metering), and the import UI shows a working state throughout, so a roomy ceiling
    /// just avoids a false timeout on a big book mid-clean.
    private static let timeout: TimeInterval = 600

    /// Clean `text`: repair extraction garbage, strip leading frontmatter, and lift out title/author.
    /// Returns the cleaned narrative + metadata. Throws a typed `CleanError` on any failure — the caller
    /// is expected to fall back to the raw text rather than block the user.
    func clean(text: String) async throws -> CleanedText {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CleanError.emptyInput }
        // Refuse a too-big book before the round-trip (the server would 413 it anyway). Use the raw
        // length the server sees, not the trimmed one.
        guard text.count <= Self.maxInputChars else { throw CleanError.tooLarge(text.count) }
        guard let url = cleanURL else { throw CleanError.badEndpoint }

        let payload = try JSONSerialization.data(withJSONObject: Self.buildRequestBody(text: text))

        var request = URLRequest(url: url, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw CleanError.network("no HTTP response")
            }
            guard http.statusCode == 200 else {
                throw CleanError.httpStatus(http.statusCode, Self.serverMessage(from: data))
            }
            return try Self.parseResponse(data)
        } catch let e as CleanError {
            throw e
        } catch {
            throw CleanError.network(error.localizedDescription)
        }
    }

    // MARK: Pure request/response helpers (unit-testable, no socket)

    /// Build the `/v1/clean` request body. Pure (no I/O). Always asks for metadata so a successful clean
    /// can also win the title/author over the regex heuristics at import.
    static func buildRequestBody(text: String) -> [String: Any] {
        ["text": text, "want_metadata": true]
    }

    /// Parse a 200 `/v1/clean` body into a `CleanedText`. Pure + `static` so it's unit-testable. A null
    /// (or missing) `title`/`author` decodes to nil; `removed_frontmatter` defaults to "" when absent. An
    /// empty/whitespace `clean_text`, or a body that isn't the expected object, throws so the caller can
    /// fall back to the raw text rather than replace a real book with nothing.
    static func parseResponse(_ data: Data) throws -> CleanedText {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CleanError.server("unexpected response shape")
        }
        // JSON null decodes to NSNull, not nil — treat either as "absent".
        let clean = (obj["clean_text"] as? String) ?? ""
        guard !clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CleanError.emptyResult
        }
        return CleanedText(
            text: clean,
            title: nonEmptyString(obj["title"]),
            author: nonEmptyString(obj["author"]),
            removedFrontmatter: (obj["removed_frontmatter"] as? String) ?? "")
    }

    /// A trimmed, non-empty `String` from a JSON value that may be a string, `NSNull`, or missing — else
    /// nil. Used so a null/blank `title`/`author` becomes nil (and never wins over a user's typed value).
    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    // MARK: Endpoint

    private var cleanURL: URL? { URL(string: baseURL + "/v1/clean") }

    /// Pull a human message out of a server error body (`{"error": "..."}`), else a short raw snippet.
    /// (Identical contract to `LocalTTSClient`'s — the server reports errors the same way on both routes.)
    private static func serverMessage(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let msg = obj["error"] as? String, !msg.isEmpty {
            return msg
        }
        return String(String(decoding: data, as: UTF8.self).prefix(200))
    }
}
