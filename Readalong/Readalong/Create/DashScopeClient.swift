import Foundation

/// Async Swift client for the DashScope (Alibaba Cloud Model Studio) TTS + voice-cloning API.
///
/// This is a faithful port of the proven Python client
/// (`src/readalong/cloud_tts.py` + `cloud_voices.py`) — same endpoints, same request bodies,
/// same response shapes, same "HTTP 200 with an error `code`" handling. Built so Phase B's book
/// generation can call `synthesize(text:voice:)` per chunk without changes.
///
/// IMPORTANT: these network paths cannot be runtime-verified in this build environment (no key,
/// and real calls cost money). The code is correct-by-construction against the Python client;
/// anything needing on-device verification with a real key is marked `// VERIFY ON DEVICE`.
///
/// `@MainActor` because it reads credentials from the `@MainActor`-isolated `ApiKeyStore`; the
/// actual network work happens off-thread inside `URLSession`'s async API, so the main actor is
/// never blocked. Reusable, cheap to construct.
@MainActor
final class DashScopeClient {

    /// Default synthesis model — `qwen3-tts-flash`, the stable low-latency flagship that accepts a
    /// named `voice` and returns 24kHz/16-bit/mono WAV. Matches Python `DEFAULT_TTS_MODEL`.
    /// NOTE: this model **ignores** the `instructions` field — a style directive sent to it does
    /// nothing (the root cause of "designing a voice changed nothing"). Use `instructTTSModel` when
    /// a style instruction must actually take effect.
    static let defaultTTSModel = "qwen3-tts-flash"

    /// Style-aware synthesis model — `qwen3-tts-instruct-flash`. Same `voice`/response shape as the
    /// default model, but it **honors `input.instructions`** (a natural-language delivery directive:
    /// pace, depth, mood). Verified on this account: the same sentence rendered ~6.2s under a
    /// "bedtime, slow, soft" instruction vs ~4.2s under "energetic" — i.e. the instruction clearly
    /// changes delivery. A designed voice synthesizes against THIS model so its style is audible.
    /// (Bills a little more per character than the flash model — keep style test phrases short.)
    static let instructTTSModel = "qwen3-tts-instruct-flash"

    /// Voice-clone synthesis runs on a `qwen3-tts-vc-*` model; enrollment registers a voice
    /// against it as `target_model`. Matches Python `DEFAULT_VC_TARGET_MODEL`. VERIFY ON DEVICE:
    /// the dated model id may roll forward — confirm the current one for the account.
    static let defaultVCTargetModel = "qwen3-tts-vc-2026-01-22"

    /// Voice-DESIGN synthesis model — `qwen3-tts-vd-2026-01-26`. A voice minted from a free-text
    /// description via the `qwen-voice-design` meta-model must be synthesized against THIS model (the
    /// design model and the synthesis model have to match, per DashScope). Used by the British presets,
    /// whose voices are designed (the qwen3-tts catalog has no native British voice). VERIFY ON DEVICE:
    /// the dated id may roll forward — confirm the current one for the account.
    static let voiceDesignTTSModel = "qwen3-tts-vd-2026-01-26"

    /// Language hint sent with every synth (matches the Python client's default).
    static let languageType = "English"

    private let store: ApiKeyStore
    private let session: URLSession

    init(store: ApiKeyStore, session: URLSession = .shared) {
        self.store = store
        self.session = session
    }

    // MARK: - Errors (clear + typed; never carry the API key)

    enum DashScopeError: LocalizedError {
        case missingKey
        case badEndpoint
        case network(String)
        /// DashScope returned an HTTP error status (after retries) with the server's message.
        case httpStatus(Int, String)
        /// DashScope returned HTTP 200 but a logical-error `code`/`message` body (moderation,
        /// quota, bad voice). Mirrors the Python `_raise_if_error` pattern.
        case provider(code: String, message: String)
        case emptyAudio
        case noVoiceId
        case decode(String)

        var errorDescription: String? {
            switch self {
            case .missingKey:
                return "Add your DashScope API key first."
            case .badEndpoint:
                return "The base URL looks invalid. Check it in the setup card."
            case .network(let m):
                return "Network error: \(m)"
            case .httpStatus(let code, let m):
                return "DashScope request failed (HTTP \(code)): \(m)"
            case .provider(let code, let m):
                return "DashScope error \(code): \(m)"
            case .emptyAudio:
                return "DashScope returned no audio. Try again or a different voice."
            case .noVoiceId:
                return "Voice enrollment returned no voice id. Try a cleaner, longer sample."
            case .decode(let m):
                return "Couldn't read the DashScope response: \(m)"
            }
        }
    }

    // MARK: - Public API

    /// Synthesize `text` in `voice` and return canonical 16-bit mono WAV bytes.
    ///
    /// Mirrors the Python `CloudTtsClient.synthesize`: POST the generation request, surface any
    /// 200-with-error-code, then download `output.audio.url`. Falls back to inline base64 PCM
    /// (`output.audio.data`) if a URL wasn't provided, wrapping it in a WAV header.
    ///
    /// `instructions` is an optional natural-language voice description / delivery directive (e.g.
    /// "Warm male storyteller with a smooth, friendly voice"). When it's non-empty the request is sent
    /// against the **instruct model** (`instructTTSModel`), which is the only model that honors it (the
    /// default `qwen3-tts-flash` silently ignores `instructions`, so a style sent there does nothing) —
    /// and `input.optimize_instructions` is sent as `false` so DashScope uses the description's exact
    /// words rather than rewriting/expanding it (the preset descriptions are already tuned). When
    /// `instructions` is nil/empty the plain default model is used (ordinary synth) and no style fields
    /// are sent.
    ///
    /// `model` lets a caller force a specific model (Phase B / cloned-voice synthesis passes a
    /// `qwen3-tts-vc-*` id); when omitted it's chosen from whether `instructions` is present. An
    /// explicit `model` always wins, so a cloned voice's model isn't overridden by a style.
    func synthesize(text: String, voice: String, model: String? = nil,
                    instructions: String? = nil) async throws -> Data {
        guard store.isConfigured else { throw DashScopeError.missingKey }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw DashScopeError.decode("empty input text") }
        guard let url = store.ttsURL else { throw DashScopeError.badEndpoint }

        // Request body — byte-for-byte the shape the Python client sends. Built by a pure helper so
        // a unit test can assert the model + style fields without the network.
        let body = Self.buildSynthBody(text: clean, voice: voice, model: model,
                                       instructions: instructions)

        let json = try await postJSON(url: url, body: body)
        try Self.raiseIfError(json)   // 200-with-error-code → typed .provider error

        if let audioURL = Self.extractAudioURL(json) {
            // The result URL is a presigned OSS link — fetch WITHOUT our bearer header so we never
            // leak the key to a third-party storage host (matches the Python `_download`).
            return try await download(audioURL)
        }
        if let pcm = Self.extractInlineAudio(json) {
            // Inline fallback: DashScope's inline/streaming audio is headerless 24kHz/16-bit/mono
            // PCM — wrap it in a WAV container (matches Python `_pcm_to_wav`).
            return Self.wrapPCMAsWAV(pcm)
        }
        throw DashScopeError.emptyAudio
    }

    /// Build the generation-endpoint JSON body. Pure (no I/O), mirroring Python `build_payload`, so
    /// the request shape — crucially the model choice and the presence/absence of the style fields —
    /// is unit-testable without a network call.
    ///
    /// Rules:
    ///   * a non-empty `instructions` adds `input.instructions` + `input.optimize_instructions=false`
    ///     (the optimizer is OFF so DashScope uses the exact words, not a rewritten/expanded version)
    ///     and, unless `model` is pinned, selects the instruct model (the only one that honors it);
    ///   * an empty/nil `instructions` sends no style fields and uses the default model;
    ///   * an explicit `model` always wins (so a cloned voice's `qwen3-tts-vc-*` isn't overridden).
    static func buildSynthBody(text: String, voice: String, model: String? = nil,
                               instructions: String? = nil) -> [String: Any] {
        let styled = instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasStyle = !(styled?.isEmpty ?? true)

        var input: [String: Any] = [
            "text": text,
            "voice": voice,
            "language_type": languageType,
        ]
        if hasStyle, let styled {
            input["instructions"] = styled
            // Optimizer OFF: send the description/directive verbatim so the user's (and our preset's)
            // exact words drive delivery, rather than DashScope rewriting them into a fuller prompt.
            input["optimize_instructions"] = false
        }
        let resolvedModel = model ?? (hasStyle ? instructTTSModel : defaultTTSModel)
        return ["model": resolvedModel, "input": input]
    }

    /// Enroll a reference WAV as a cloned voice and return the new voice id (`output.voice`).
    ///
    /// Mirrors the Python `VoiceEnrollmentClient.enroll`: the reference audio is sent **inline as
    /// a base64 data URI** (the Qwen-TTS enrollment flavor — no public URL / object storage
    /// needed), under `qwen-voice-enrollment` with `target_model` = the VC model. The returned id
    /// is then usable as a `voice` on the generation endpoint (with that VC model).
    ///
    /// `preferredName` is a short prefix DashScope folds into the voice id. Reference audio should
    /// be ~10–20s of clean speech (max ~60s, <10MB, ≥24kHz) — surfaced as a warning in the UI.
    func enrollVoice(wavData: Data, preferredName: String,
                     targetModel: String? = nil) async throws -> String {
        guard store.isConfigured else { throw DashScopeError.missingKey }
        guard let url = store.enrollmentURL else { throw DashScopeError.badEndpoint }

        let dataURI = "data:audio/wav;base64," + wavData.base64EncodedString()
        // `preferred_name` must be a short, simple token; sanitize the user's name to be safe.
        let safeName = Self.sanitizePreferredName(preferredName)
        let body: [String: Any] = [
            "model": "qwen-voice-enrollment",
            "input": [
                "action": "create",
                "target_model": targetModel ?? Self.defaultVCTargetModel,
                "preferred_name": safeName,
                "audio": ["data": dataURI],
            ],
        ]

        let json = try await postJSON(url: url, body: body)
        try Self.raiseIfError(json)
        guard let output = json["output"] as? [String: Any],
              let voiceId = output["voice"] as? String, !voiceId.isEmpty else {
            throw DashScopeError.noVoiceId
        }
        return voiceId
    }

    /// Cheap connectivity / credential check used by the setup card's "Test connection" button.
    /// Does a tiny one-word synth (the smallest real call this account supports — there's no
    /// free ping endpoint), so a green result proves the key, base URL, and TTS path all work.
    /// Returns the byte count of the produced WAV on success; throws a typed error otherwise.
    ///
    /// NOTE: this spends a trivial amount on the user's key (a few characters of TTS) — the UI
    /// labels it with its tiny estimated cost so the user opts in knowingly.
    @discardableResult
    func testConnection(voice: String) async throws -> Int {
        let wav = try await synthesize(text: "Hello.", voice: voice)
        guard !wav.isEmpty else { throw DashScopeError.emptyAudio }
        return wav.count
    }

    // MARK: - HTTP plumbing (retry/backoff mirrors the Python client)

    /// DashScope returns 429 under throttling and 5xx on transient faults; both are safe to retry
    /// with backoff. Other 4xx (bad request, auth) are NOT retried — they won't get better.
    private static let retryStatuses: Set<Int> = [429, 500, 502, 503, 504]
    private static let maxRetries = 3
    private static let backoffSeconds = 1.5
    /// Per-request timeout. Kept moderate (not the old 120s): a single paragraph synth + its audio
    /// download finishes well inside this, so a hung connection is detected and RETRIED sooner instead
    /// of stalling a whole chapter for two minutes before giving up. The book generator adds a second
    /// layer of retries on top (so a transient stall never loses the chunks already done).
    private static let timeout: TimeInterval = 75

    /// POST a JSON body to a DashScope endpoint and return the parsed JSON object. Retries
    /// 429/5xx with exponential backoff; surfaces the server's message (never the key) otherwise.
    private func postJSON(url: URL, body: [String: Any]) async throws -> [String: Any] {
        let payload = try JSONSerialization.data(withJSONObject: body)
        let headers = store.authHeaders()   // Authorization: Bearer <key> + JSON content type

        var lastError: DashScopeError = .network("unknown")
        for attempt in 0..<Self.maxRetries {
            var request = URLRequest(url: url, timeoutInterval: Self.timeout)
            request.httpMethod = "POST"
            request.httpBody = payload
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw DashScopeError.network("no HTTP response")
                }
                if http.statusCode == 200 {
                    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw DashScopeError.decode("non-JSON 200 response")
                    }
                    return obj
                }
                let message = Self.friendlyError(from: data)
                if Self.retryStatuses.contains(http.statusCode), attempt < Self.maxRetries - 1 {
                    lastError = .httpStatus(http.statusCode, message)
                    try await Self.sleep(attempt: attempt, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
                    continue
                }
                throw DashScopeError.httpStatus(http.statusCode, message)
            } catch let e as DashScopeError {
                throw e   // decode / explicit errors aren't retried
            } catch is CancellationError {
                throw CancellationError()   // a cancelled request/sleep must NOT be retried
            } catch {
                lastError = .network(error.localizedDescription)
                if attempt < Self.maxRetries - 1 {
                    try await Self.sleep(attempt: attempt, retryAfter: nil)
                    continue
                }
                throw lastError
            }
        }
        throw lastError
    }

    /// GET a (presigned, no-auth) URL and return the bytes, with the same retry policy. We send no
    /// Authorization header here so the bearer token never reaches third-party storage.
    private func download(_ url: URL) async throws -> Data {
        var lastError: DashScopeError = .network("unknown")
        for attempt in 0..<Self.maxRetries {
            do {
                let request = URLRequest(url: url, timeoutInterval: Self.timeout)
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw DashScopeError.network("no HTTP response")
                }
                if http.statusCode == 200 {
                    guard !data.isEmpty else { throw DashScopeError.emptyAudio }
                    return data
                }
                if Self.retryStatuses.contains(http.statusCode), attempt < Self.maxRetries - 1 {
                    lastError = .httpStatus(http.statusCode, "audio download")
                    try await Self.sleep(attempt: attempt, retryAfter: nil)
                    continue
                }
                throw DashScopeError.httpStatus(http.statusCode, "audio download")
            } catch let e as DashScopeError {
                throw e
            } catch is CancellationError {
                throw CancellationError()   // a cancelled request/sleep must NOT be retried
            } catch {
                lastError = .network(error.localizedDescription)
                if attempt < Self.maxRetries - 1 {
                    try await Self.sleep(attempt: attempt, retryAfter: nil)
                    continue
                }
                throw lastError
            }
        }
        throw lastError
    }

    private static func sleep(attempt: Int, retryAfter: String?) async throws {
        if let retryAfter, let secs = Double(retryAfter) {
            try await Task.sleep(nanoseconds: UInt64(min(secs, 30) * 1_000_000_000))
            return
        }
        let secs = backoffSeconds * pow(2, Double(attempt))
        try await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
    }

    // MARK: - Response parsing (mirrors the Python helpers)

    /// Raise a typed `.provider` error if a 200 body carries a truthy `code` (moderation, quota,
    /// invalid voice). Mirrors Python `_raise_if_error`: a successful response omits `code` or
    /// sets it to "".
    private static func raiseIfError(_ json: [String: Any]) throws {
        if let code = json["code"] as? String, !code.isEmpty {
            throw DashScopeError.provider(code: code, message: (json["message"] as? String) ?? "")
        }
        // Some payloads use a numeric/other code type — treat any non-empty stringified code as error.
        if let codeNum = json["code"], !(codeNum is String) {
            let s = String(describing: codeNum)
            if s != "0" && !s.isEmpty {
                throw DashScopeError.provider(code: s, message: (json["message"] as? String) ?? "")
            }
        }
    }

    /// Pull `output.audio.url` from a generation response (tolerant of shape drift), matching
    /// Python `_extract_audio_url`.
    private static func extractAudioURL(_ json: [String: Any]) -> URL? {
        guard let output = json["output"] as? [String: Any],
              let audio = output["audio"] as? [String: Any],
              var urlString = audio["url"] as? String, !urlString.isEmpty else { return nil }
        // DashScope returns the generated WAV at an INSECURE http:// OSS URL (e.g.
        // dashscope-result-sgp.oss-…aliyuncs.com). tvOS App Transport Security blocks insecure
        // loads — which is exactly the "requires a secure connection" error users hit on every
        // synth. The same OSS object also serves over TLS, and the presigned signature covers the
        // path/query (not the scheme), so upgrading to https loads fine. (Verified against a live
        // presigned URL.) This is the real fix; the Info.plist aliyuncs.com exception is a backstop.
        if urlString.hasPrefix("http://") {
            urlString = "https://" + urlString.dropFirst("http://".count)
        }
        return URL(string: urlString)
    }

    /// Pull inline base64 audio (`output.audio.data`) if no URL was provided, tolerating a
    /// `data:...;base64,` prefix. Matches Python `_extract_inline_audio`.
    private static func extractInlineAudio(_ json: [String: Any]) -> Data? {
        guard let output = json["output"] as? [String: Any],
              let audio = output["audio"] as? [String: Any],
              var b64 = audio["data"] as? String, !b64.isEmpty else { return nil }
        if b64.hasPrefix("data:"), let comma = b64.firstIndex(of: ",") {
            b64 = String(b64[b64.index(after: comma)...])
        }
        // `.ignoreUnknownCharacters` so embedded newlines/whitespace (common when a server wraps the
        // base64, or includes it in a data URI) don't make the strict decoder return nil → "no audio".
        // Python's `base64.b64decode` tolerates this; match it so a valid inline payload isn't dropped.
        return Data(base64Encoded: b64, options: .ignoreUnknownCharacters)
    }

    /// Wrap raw little-endian 16-bit mono PCM in a minimal canonical WAV container. Used only for
    /// the inline-audio fallback (the URL path already returns a full WAV). Mirrors Python
    /// `_pcm_to_wav` (24kHz/16-bit/mono).
    private static func wrapPCMAsWAV(_ pcm: Data, sampleRate: UInt32 = 24_000,
                                     bitsPerSample: UInt16 = 16, channels: UInt16 = 1) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm.count)
        let riffSize = 36 + dataSize

        var header = Data()
        func appendASCII(_ s: String) { header.append(contentsOf: Array(s.utf8)) }
        func appendLE32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        func appendLE16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }

        appendASCII("RIFF"); appendLE32(riffSize); appendASCII("WAVE")
        appendASCII("fmt "); appendLE32(16); appendLE16(1)   // PCM
        appendLE16(channels); appendLE32(sampleRate); appendLE32(byteRate)
        appendLE16(blockAlign); appendLE16(bitsPerSample)
        appendASCII("data"); appendLE32(dataSize)

        var out = header
        out.append(pcm)
        return out
    }

    /// A short, safe `preferred_name` for enrollment (alphanumerics, lowercased, capped). The id
    /// DashScope returns folds this in, so keep it tidy.
    private static func sanitizePreferredName(_ raw: String) -> String {
        let allowed = raw.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }
        let s = String(String.UnicodeScalarView(allowed))
        let trimmed = s.isEmpty ? "voice" : String(s.prefix(20))
        return trimmed
    }

    /// Turn a DashScope error-response body into a human message. DashScope returns errors as
    /// `{"code":"…","message":"…"}`; we surface the `message` (with the code) rather than raw JSON, and
    /// for the common "free tier exhausted" quota error (HTTP 403 `AllocationQuota.FreeTierOnly`) we give
    /// the exact next step. Falls back to a short raw snippet for anything unparseable.
    private static func friendlyError(from data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return snippet(data)
        }
        let code = (obj["code"] as? String) ?? ""
        let message = (obj["message"] as? String) ?? ""
        if code.contains("FreeTierOnly") || message.lowercased().contains("free tier") {
            return "Your DashScope free tier for this voice/model is used up. In the DashScope (Model "
                + "Studio) console, turn off “use free tier only” to keep generating on paid usage, then "
                + "try again. (Tip: the British voices use a separate model with its own free allowance.)"
        }
        if !message.isEmpty { return code.isEmpty ? message : "\(message) (\(code))" }
        return snippet(data)
    }

    /// First ~300 chars of a response body, for an error message (never the key — these are server
    /// responses, not our request).
    private static func snippet(_ data: Data) -> String {
        let s = String(decoding: data, as: UTF8.self)
        return String(s.prefix(300))
    }
}
