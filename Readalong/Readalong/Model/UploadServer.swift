import Foundation
import Network
import Observation
import UIKit            // UIImage — validate uploaded cover images decode (issue #5)

struct HTTPResponse {
    let status: Int
    let contentType: String
    let body: Data
    init(_ s: Int, _ c: String, _ b: Data) { status = s; contentType = c; body = b }

    /// JSON convenience — never throws (falls back to an empty object).
    static func json(_ status: Int, _ object: [String: Any]) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return HTTPResponse(status, "application/json; charset=utf-8", data)
    }

    static func text(_ status: Int, _ s: String) -> HTTPResponse {
        HTTPResponse(status, "text/plain; charset=utf-8", Data(s.utf8))
    }

    /// Standard reason phrase for the status line.
    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        default:  return "OK"
        }
    }
}

/// Parsed request line + the headers we care about. Pure value type so the
/// parsing logic is unit-testable without a live socket.
struct HTTPRequestHead {
    var method = ""
    var path = ""
    var contentLength = 0
    var chunked = false
    var expectContinue = false // client sent "Expect: 100-continue" (curl does for uploads)
    var headerEnd = 0          // byte offset in the buffer just past "\r\n\r\n"

    /// Returns the head once the full header block is present, else nil.
    static func parse(_ buffer: Data) -> HTTPRequestHead? {
        guard let r = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var head = HTTPRequestHead()
        head.headerEnd = r.upperBound
        let lines = String(decoding: buffer.subdata(in: 0..<r.lowerBound), as: UTF8.self)
            .components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ", omittingEmptySubsequences: true).map(String.init) ?? []
        if parts.count >= 2 { head.method = parts[0].uppercased(); head.path = parts[1] }
        for line in lines.dropFirst() {
            let l = line.lowercased()
            if l.hasPrefix("content-length:") {
                head.contentLength = max(0, Int(line.dropFirst("content-length:".count)
                    .trimmingCharacters(in: .whitespaces)) ?? 0)
            } else if l.hasPrefix("transfer-encoding:"), l.contains("chunked") {
                head.chunked = true
            } else if l.hasPrefix("expect:"), l.contains("100-continue") {
                head.expectContinue = true
            }
        }
        return head
    }

    /// Last path component, percent-decoded, with any directory parts stripped.
    /// Prevents path traversal AND flattens folder-relative upload paths (e.g. a
    /// "MyBook/ch0.wav" from a folder selection) to a bare basename — which is how
    /// the manifest references its files, so they always match.
    ///
    /// `lastPathComponent` strips directory parts, but for a path that decodes to "."
    /// or ".." it returns that dot-name verbatim — and `appendingPathComponent("..")`
    /// then resolves to staging's PARENT, escaping the sandbox. So we reject the
    /// dot-only relative names (and any embedded NUL, which has no business in a
    /// filename) by returning "", which the streaming path rejects with 400.
    func safeFileName() -> String {
        let raw = (path.removingPercentEncoding ?? path).replacingOccurrences(of: "/file/", with: "")
        var name = (raw as NSString).lastPathComponent
        name = name.replacingOccurrences(of: "\0", with: "")
        if name == "." || name == ".." { return "" }
        return name
    }
}

/// A tiny on-device HTTP server so you can upload a Readalong package from a
/// computer/phone on the same Wi-Fi — no external hosting needed. Modelled on
/// VLC for Apple TV's "Wi-Fi Upload": open the shown address, drop your files in.
@Observable
final class UploadServer {
    var urlString: String?
    var status = "Starting…"
    var receivedFiles: [String] = []
    var importedBook: Book?

    /// Cover-upload mode (issue #5): when non-nil, the server serves a simple "send one image"
    /// page and adopts the first valid image it receives as this book's custom cover (via
    /// `CoverStore.setImage`) instead of importing a package. Set by `startCoverMode(for:)`.
    private(set) var coverTargetBookId: String?
    /// Set true once a custom cover image has been accepted, so the UI can show success.
    var coverApplied = false

    /// Voice-sample mode (Create tab): when true, the server serves a simple "send one audio
    /// file" page and holds the first valid WAV it receives in `receivedVoiceSample`, for the
    /// Voice Lab to enroll as a cloned voice. Like cover mode, it reuses the same streaming
    /// machinery but adopts the upload instead of importing a package. Set by `startVoiceSampleMode()`.
    private(set) var voiceSampleMode = false
    /// The WAV bytes of an accepted voice sample (nil until one arrives). The UI observes this and
    /// kicks off `DashScopeClient.enrollVoice` when it appears.
    var receivedVoiceSample: Data?
    /// Cap on a voice sample upload. DashScope wants ≤ ~60s of ≥24kHz speech; ~10MB is a generous
    /// ceiling for that (a clean 30s 24kHz/16-bit mono WAV is ~1.4MB). Shown on the upload page.
    static let maxVoiceSampleBytes = 10 * 1024 * 1024            // 10 MB

    /// Voice-download mode (Create tab): when non-empty, the server is a *download* handoff — it
    /// serves a small "grab this voice" page that links the staged files (the sample WAV + a
    /// notes/manifest JSON) so a voice can be re-cloned elsewhere. Set by `startDownloadMode(...)`.
    /// ALSO used for the **audiobook download** handoff (Phase B): the same download machinery
    /// serves a generated book's package files (per-chapter WAVs + readalong.json). The page copy is
    /// chosen by `downloadKind`.
    /// Maps a served file name → its bytes, kept in memory (these payloads are small).
    private var downloadFiles: [String: Data] = [:]
    /// Human title shown on the download page (e.g. the voice name, or the book title).
    private var downloadTitle = ""
    /// Whether the active download handoff is a voice export or a generated audiobook (page copy).
    private var downloadKind: DownloadKind = .voice
    enum DownloadKind { case voice, book }
    var isDownloadMode: Bool { !downloadFiles.isEmpty }

    /// Book-source mode (Create tab, Phase B): when true, the server serves a "send a .txt or .pdf"
    /// page and holds the first valid text/PDF it receives in `receivedSource` for the Create-a-Book
    /// flow to parse (plain text directly; PDF via CoreGraphics). Reuses the same streaming machinery as
    /// the voice-sample / cover modes. Set by `startBookSourceMode()`.
    private(set) var bookSourceMode = false
    /// The bytes + original filename of an accepted source document (nil until one arrives). The UI
    /// observes this and parses it (extracting text + the coverage warning).
    var receivedSource: ReceivedSource?
    struct ReceivedSource: Equatable { let name: String; let data: Data }
    /// Cap on a source upload. Books are text/PDF; 64 MB is generous for a long PDF while guarding
    /// against an accidental huge file. Shown on the upload page.
    static let maxSourceBytes = 64 * 1024 * 1024                 // 64 MB

    /// API-key-CSV mode (Create tab): when true, the server serves a "send your API-key CSV" page and
    /// parses the first `.csv`/text file it receives, holding the extracted credentials in
    /// `receivedApiKey` for the setup view to store in the Keychain. Like the cover/voice modes it
    /// reuses the streaming machinery but adopts the upload instead of importing a package. Set by
    /// `startApiKeyMode()`.
    private(set) var apiKeyMode = false
    /// The parsed credentials from an accepted API-key CSV (nil until one arrives): the `sk-…` key and
    /// the CSV's optional workspace `dashScope` base URL. The UI observes this and calls
    /// `ApiKeyStore.applyFromCSV` so the key is stored and `isConfigured` flips. NEVER logged.
    var receivedApiKey: ParsedApiKey?
    struct ParsedApiKey: Equatable { let key: String; let baseURL: String? }
    /// Cap on an API-key CSV upload. These exports are tiny (a few hundred bytes); 256 KB is a generous
    /// ceiling that still rejects an accidental huge/wrong file outright. Shown on the upload page.
    static let maxApiKeyBytes = 256 * 1024                       // 256 KB

    /// The port the listener is actually bound to (nil until ready). Exposed for tests.
    private(set) var boundPort: UInt16?

    /// Reject a single uploaded file larger than this (guards against runaway
    /// Content-Length values; real packages are well under it).
    static let maxFileBytes = 4 * 1024 * 1024 * 1024            // 4 GiB
    /// Cap on the cover image specifically (cover art should be small artwork, not
    /// a giant photo). Enforced at import time in `installFromStaging`, and shown
    /// to the user on the upload page. Keep this in sync with the page copy.
    static let maxCoverBytes = 5 * 1024 * 1024                  // 5 MB
    /// Refuse to buffer an unreasonably large header block before "\r\n\r\n".
    static let maxHeaderBytes = 64 * 1024                       // 64 KiB

    private var listener: NWListener?
    private var port: UInt16 = 0
    private var attempts = 0
    let staging: URL
    private let queue = DispatchQueue(label: "readalong.upload")

    init() {
        staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("ra-staging-\(UUID().uuidString)")
    }

    /// Start the server. `preferredPort` is honoured when given (used by tests);
    /// otherwise a friendly random port is tried first, falling back to an
    /// OS-assigned ephemeral port if that's busy — so it can't get wedged.
    func start(preferredPort: UInt16? = nil) {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        receivedFiles = []; importedBook = nil
        coverTargetBookId = nil; coverApplied = false
        voiceSampleMode = false; receivedVoiceSample = nil
        bookSourceMode = false; receivedSource = nil
        apiKeyMode = false; receivedApiKey = nil
        downloadFiles = [:]; downloadTitle = ""; downloadKind = .voice
        attempts = 0
        port = preferredPort ?? UInt16.random(in: 8080...8099)
        startListener()
    }

    /// Start in cover-upload mode for `bookId`: the page asks for a single image, and the first
    /// valid image received becomes that book's custom cover (issue #5). Reuses the same
    /// listener/streaming machinery as a package import.
    func startCoverMode(for bookId: String, preferredPort: UInt16? = nil) {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        receivedFiles = []; importedBook = nil
        coverTargetBookId = bookId; coverApplied = false
        voiceSampleMode = false; receivedVoiceSample = nil
        bookSourceMode = false; receivedSource = nil
        apiKeyMode = false; receivedApiKey = nil
        downloadFiles = [:]; downloadTitle = ""; downloadKind = .voice
        attempts = 0
        port = preferredPort ?? UInt16.random(in: 8080...8099)
        startListener()
    }

    /// Start in voice-sample mode (Create tab): the page asks for a single audio file, and the
    /// first valid WAV received is held in `receivedVoiceSample` for the Voice Lab to enroll.
    /// Reuses the same listener/streaming machinery as cover mode.
    func startVoiceSampleMode(preferredPort: UInt16? = nil) {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        receivedFiles = []; importedBook = nil
        coverTargetBookId = nil; coverApplied = false
        voiceSampleMode = true; receivedVoiceSample = nil
        bookSourceMode = false; receivedSource = nil
        apiKeyMode = false; receivedApiKey = nil
        downloadFiles = [:]; downloadTitle = ""; downloadKind = .voice
        attempts = 0
        port = preferredPort ?? UInt16.random(in: 8080...8099)
        startListener()
    }

    /// Start in book-source mode (Create tab, Phase B): the page asks for a single .txt or .pdf, and
    /// the first valid one received is held in `receivedSource` for the Create-a-Book flow to parse.
    /// Reuses the same listener/streaming machinery as the voice-sample mode.
    func startBookSourceMode(preferredPort: UInt16? = nil) {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        receivedFiles = []; importedBook = nil
        coverTargetBookId = nil; coverApplied = false
        voiceSampleMode = false; receivedVoiceSample = nil
        bookSourceMode = true; receivedSource = nil
        apiKeyMode = false; receivedApiKey = nil
        downloadFiles = [:]; downloadTitle = ""; downloadKind = .voice
        attempts = 0
        port = preferredPort ?? UInt16.random(in: 8080...8099)
        startListener()
    }

    /// Start in API-key-CSV mode (Create tab): the page asks for a single Alibaba Model Studio
    /// "API key" CSV export, and the first valid one received is parsed (via `ApiKeyStore.parseKeyCSV`)
    /// into `receivedApiKey` for the setup view to store in the Keychain — so the key can be uploaded
    /// over Wi-Fi instead of typed on the TV. Reuses the same listener/streaming machinery as the other
    /// upload modes.
    func startApiKeyMode(preferredPort: UInt16? = nil) {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        receivedFiles = []; importedBook = nil
        coverTargetBookId = nil; coverApplied = false
        voiceSampleMode = false; receivedVoiceSample = nil
        bookSourceMode = false; receivedSource = nil
        apiKeyMode = true; receivedApiKey = nil
        downloadFiles = [:]; downloadTitle = ""; downloadKind = .voice
        attempts = 0
        port = preferredPort ?? UInt16.random(in: 8080...8099)
        startListener()
    }

    /// Start in download mode (Create tab): serve a small page that hands off `files` (name → bytes)
    /// for download. Two flavors via `kind`:
    ///   * `.voice` — a voice export (sample WAV + notes JSON) to re-clone elsewhere.
    ///   * `.book`  — a generated audiobook package (per-chapter WAVs + readalong.json) to keep or
    ///                move to another device (Phase B's download-the-finished-audiobook step).
    /// Read-only: GET `/` shows the page, GET `/file/<name>` returns a file. `title` labels the page.
    func startDownloadMode(title: String, files: [String: Data], kind: DownloadKind = .voice,
                           preferredPort: UInt16? = nil) {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        receivedFiles = []; importedBook = nil
        coverTargetBookId = nil; coverApplied = false
        voiceSampleMode = false; receivedVoiceSample = nil
        bookSourceMode = false; receivedSource = nil
        apiKeyMode = false; receivedApiKey = nil
        downloadFiles = files; downloadTitle = title; downloadKind = kind
        attempts = 0
        port = preferredPort ?? UInt16.random(in: 8080...8099)
        startListener()
    }

    private func startListener() {
        listener?.cancel()
        // port 0 → let the OS pick a guaranteed-free ephemeral port.
        let nwport = NWEndpoint.Port(rawValue: port) ?? .any
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: nwport)
            l.newConnectionHandler = { [weak self] conn in
                guard let self else { conn.cancel(); return }
                HTTPConnection(conn: conn, server: self, queue: self.queue).start()
            }
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actual = self.listener?.port?.rawValue ?? self.port
                    if let ip = UploadServer.deviceIP() {
                        self.setMain {
                            $0.boundPort = actual
                            $0.urlString = "http://\(ip):\(actual)"
                            $0.status = "Ready — open this address on a computer or phone on the same Wi-Fi."
                        }
                    } else {
                        self.setMain {
                            $0.boundPort = actual
                            $0.urlString = nil
                            $0.status = "Connect your Apple TV to Wi-Fi, then reopen this screen."
                        }
                    }
                case .failed:
                    self.attempts += 1
                    if self.attempts < 4 {
                        self.port = UInt16.random(in: 8080...8099)          // busy port → try another
                        self.queue.async { self.startListener() }
                    } else if self.port != 0 {
                        self.port = 0                                       // last resort → ephemeral, always free
                        self.queue.async { self.startListener() }
                    } else {
                        self.setMain { $0.status = "Couldn’t start the upload server. Try reopening this screen." }
                    }
                default: break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            setMain { $0.status = "Couldn’t start server: \(error.localizedDescription)" }
        }
    }

    func stop() {
        listener?.cancel(); listener = nil
        boundPort = nil
        try? FileManager.default.removeItem(at: staging)
    }

    /// Runs on the server queue. PUT /file/ is handled by the connection's
    /// streaming path; this serves the page and the import/CORS endpoints.
    func handle(method: String, path: String, body: Data) -> HTTPResponse {
        switch method {
        case "OPTIONS":
            return HTTPResponse(204, "text/plain", Data())
        case "GET", "HEAD":
            if path == "/" || path.hasPrefix("/?") {
                // Pick the page for the current mode: download (voice or book), book-source,
                // voice-sample, single-image cover, or the full package importer (the default).
                let html: String
                if isDownloadMode { html = downloadPage() }
                else if apiKeyMode { html = UploadServer.apiKeyPage }
                else if bookSourceMode { html = UploadServer.bookSourcePage }
                else if voiceSampleMode { html = UploadServer.voiceSamplePage }
                else if coverTargetBookId != nil { html = UploadServer.coverPage }
                else { html = UploadServer.page }
                let r = HTTPResponse(200, "text/html; charset=utf-8", Data(html.utf8))
                return method == "HEAD" ? HTTPResponse(200, r.contentType, Data()) : r
            }
            // Download mode: serve a staged file by name (GET /file/<name>).
            if isDownloadMode, path.hasPrefix("/file/") {
                let name = (path.removingPercentEncoding ?? path)
                    .replacingOccurrences(of: "/file/", with: "")
                guard let data = downloadFiles[(name as NSString).lastPathComponent] else {
                    return .text(404, "not found")
                }
                let r = HTTPResponse(200, Self.contentType(forFileName: name), data)
                return method == "HEAD" ? HTTPResponse(200, r.contentType, Data()) : r
            }
            return .text(404, "not found")
        case "POST" where path == "/import":
            do {
                let book = try ImportedBooks.installFromStaging(staging)
                setMain {
                    $0.importedBook = book
                    $0.receivedFiles = []
                    $0.status = "Imported “\(book.title)”. You can close this page."
                }
                return .json(200, ["ok": true, "title": book.title, "chapters": book.chapters.count])
            } catch let e as ImportedBooks.ImportError {
                let message = e.errorDescription ?? "Import failed."
                setMain { $0.status = "Import failed: \(message)" }
                var obj: [String: Any] = ["ok": false, "error": message]
                if case let .missingFiles(names) = e { obj["missing"] = names }
                return .json(400, obj)
            } catch {
                setMain { $0.status = "Import failed: \(error.localizedDescription)" }
                return .json(400, ["ok": false, "error": error.localizedDescription])
            }
        case "POST", "PUT":
            return .text(404, "not found")        // POST to a non-import path, or PUT to a non-/file path
        default:
            return .text(405, "method not allowed")
        }
    }

    private func setMain(_ f: @escaping (UploadServer) -> Void) {
        DispatchQueue.main.async { f(self) }
    }

    static func deviceIP() -> String? {
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0, let first = ptr else { return nil }
        defer { freeifaddrs(ptr) }
        var fallback: String?
        for i in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let f = i.pointee
            guard let addr = f.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            guard f.ifa_flags & UInt32(IFF_UP) != 0, f.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            if ip.hasPrefix("169.254") || ip == "127.0.0.1" { continue }
            if String(cString: f.ifa_name).hasPrefix("en") { return ip }   // prefer Wi-Fi/Ethernet
            if fallback == nil { fallback = ip }
        }
        return fallback
    }

    func fileReceived(_ name: String) {
        setMain { if !$0.receivedFiles.contains(name) { $0.receivedFiles.append(name) } }
        // In cover mode, the first valid image received becomes the book's custom cover.
        if coverTargetBookId != nil { adoptCover(named: name) }
        // In voice-sample mode, the first valid WAV becomes the enrollment sample.
        if voiceSampleMode { adoptVoiceSample(named: name) }
        // In book-source mode, the first valid .txt/.pdf becomes the source document.
        if bookSourceMode { adoptSource(named: name) }
        // In API-key mode, the first valid CSV is parsed into the credentials for the setup view.
        if apiKeyMode { adoptApiKey(named: name) }
    }

    /// Source-document extensions we accept for book creation. PDF and plain text only — the brief
    /// is explicit that there's no OCR, so a PDF must carry real selectable text (checked later when
    /// the Create flow parses it and computes the coverage warning).
    private static let sourceExts: Set<String> = ["txt", "text", "md", "markdown", "pdf"]

    /// Validate a just-uploaded staging file as a book source (right extension, within the cap,
    /// non-empty) and, if good, load its bytes into `receivedSource` for the Create-a-Book flow.
    /// The deeper check (does a PDF actually contain text?) happens in `BookSource` on tvOS so the
    /// text-coverage warning can be shown; here we only gate on type/size/non-emptiness.
    private func adoptSource(named name: String) {
        guard receivedSource == nil else { return }
        let url = staging.appendingPathComponent(name)

        guard UploadServer.sourceExts.contains(url.pathExtension.lowercased()) else {
            setMain { $0.status = "“\(name)” isn’t a .txt or .pdf. Send a text file or a PDF with selectable text." }
            return
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else {
            setMain { $0.status = "That file was empty. Send a .txt or .pdf with the book text." }
            return
        }
        guard size <= UploadServer.maxSourceBytes else {
            let mb = Double(size) / 1_048_576
            setMain { $0.status = String(format: "That file is %.1f MB — keep the source under 64 MB.", mb) }
            return
        }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            setMain { $0.status = "That file couldn’t be read. Try a different one." }
            return
        }
        setMain {
            $0.receivedSource = ReceivedSource(name: name, data: data)
            $0.status = "Source received. Setting up your book on your Apple TV…"
        }
    }

    /// Extensions we accept for an API-key CSV. The export is a `.csv`, but we also accept `.txt`
    /// (some people re-save it) — the parser is what actually validates the contents, so we're
    /// lenient on the extension and strict on whether an `apiKey` row was found.
    private static let apiKeyExts: Set<String> = ["csv", "txt", "text"]

    /// Validate a just-uploaded staging file as an API-key CSV (right extension, within the small cap,
    /// non-empty, decodes as text) and parse it via `ApiKeyStore.parseKeyCSV`. On success, hold the
    /// extracted key + endpoint in `receivedApiKey` for the setup view to store; on any failure leave
    /// it nil and surface a clear status. The key itself is NEVER put into a status message or logged.
    private func adoptApiKey(named name: String) {
        guard receivedApiKey == nil else { return }
        let url = staging.appendingPathComponent(name)

        guard UploadServer.apiKeyExts.contains(url.pathExtension.lowercased()) else {
            setMain { $0.status = "“\(name)” isn’t a .csv. Send the “…apiKey-….csv” file from Alibaba Model Studio." }
            return
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else {
            setMain { $0.status = "That file was empty. Send your API-key CSV from Alibaba Model Studio." }
            return
        }
        guard size <= UploadServer.maxApiKeyBytes else {
            setMain { $0.status = "That file is too large to be an API-key CSV. Send the small “…apiKey-….csv” export." }
            return
        }
        // Decode as UTF-8 text (tolerating a BOM / Latin-1-ish bytes via lossy decoding).
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            setMain { $0.status = "That file couldn’t be read. Try exporting the API-key CSV again." }
            return
        }
        let text = String(decoding: data, as: UTF8.self)
        guard let parsed = ApiKeyStore.parseKeyCSV(text) else {
            setMain { $0.status = "Couldn’t find an apiKey in that file. Send the API-key CSV exported from Alibaba Model Studio." }
            return
        }
        setMain {
            $0.receivedApiKey = ParsedApiKey(key: parsed.key, baseURL: parsed.baseURL)
            $0.status = "API key received. Setting up Create on your Apple TV…"
        }
    }

    /// Audio extensions we accept for a voice sample. WAV is required by the enrollment path
    /// (16-bit mono PCM); we accept a couple of common containers but warn on the page that WAV
    /// gives the most reliable result.
    private static let audioExts: Set<String> = ["wav", "m4a", "mp3", "aac", "caf"]

    /// Validate a just-uploaded staging file as a voice sample (audio extension, within the size
    /// cap, non-empty) and, if good, load its bytes into `receivedVoiceSample` for the Voice Lab.
    /// Rejected files surface a clear status and leave `receivedVoiceSample` nil.
    private func adoptVoiceSample(named name: String) {
        guard receivedVoiceSample == nil else { return }
        let url = staging.appendingPathComponent(name)

        guard UploadServer.audioExts.contains(url.pathExtension.lowercased()) else {
            setMain { $0.status = "“\(name)” isn’t an audio file. Send a WAV of about 10–30 seconds of clean speech." }
            return
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else {
            setMain { $0.status = "That file was empty. Try again with a short voice recording." }
            return
        }
        guard size <= UploadServer.maxVoiceSampleBytes else {
            let mb = Double(size) / 1_048_576
            setMain { $0.status = String(format: "That clip is %.1f MB — keep voice samples under 10 MB (about 60 seconds).", mb) }
            return
        }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            setMain { $0.status = "That file couldn’t be read. Try a different recording." }
            return
        }
        setMain {
            $0.receivedVoiceSample = data
            $0.status = "Voice sample received. Creating your cloned voice on your Apple TV…"
        }
    }

    /// Image file extensions we accept for a custom cover (mirrors the import-cover allow-list).
    private static let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp"]

    /// Validate a just-uploaded staging file as a cover image (right type, within the size cap,
    /// actually decodes) and, if good, hand it to `CoverStore.setImage` and report success.
    /// Rejected files leave the previous cover untouched and surface a clear status.
    private func adoptCover(named name: String) {
        guard let bookId = coverTargetBookId, !coverApplied else { return }
        let url = staging.appendingPathComponent(name)

        guard UploadServer.imageExts.contains(url.pathExtension.lowercased()) else {
            setMain { $0.status = "“\(name)” isn’t an image. Send a PNG or JPG cover." }
            return
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= UploadServer.maxCoverBytes else {
            let mb = Double(size) / 1_048_576
            setMain { $0.status = String(format: "That image is %.1f MB — covers must be 5 MB or smaller.", mb) }
            return
        }
        // Confirm it actually decodes as an image (guards against a mislabeled file).
        guard let data = try? Data(contentsOf: url), UIImage(data: data) != nil else {
            setMain { $0.status = "That file couldn’t be read as an image. Try a different one." }
            return
        }

        // Persist the cover from the in-memory bytes NOW, on this (server) queue, while the staging
        // file is still around. Previously we deferred a copy-from-staging to the main queue, which
        // raced `stop()` deleting the staging dir when the user left the upload sheet — the copy
        // then failed and the cover never changed on device. Writing the already-read bytes here
        // is race-free. CoverStore posts CoverStore.didChange so the library/reader/picker refresh.
        let ext = url.pathExtension
        let ok = CoverStore.setImage(bookId: bookId, data: data, ext: ext)
        setMain {
            $0.coverApplied = ok
            $0.status = ok ? "New cover applied. You can close this page."
                           : "Couldn’t save the cover. Try again."
        }
    }

    static let page = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <title>Readalong — Add a Book</title>
    <style>
    :root{--bg:#0b0c10;--card:#16181f;--line:#2a2d36;--fg:#f5f5f7;--muted:#a7a7ad;--accent:#65d1ff;--ok:#b6f09c;--bad:#ff8a8a}
    *{box-sizing:border-box}
    body{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;background:var(--bg);color:var(--fg);max-width:680px;margin:0 auto;padding:40px 20px env(safe-area-inset-bottom,20px)}
    h1{font-weight:800;font-size:28px;margin:0 0 6px}
    .muted{color:var(--muted)}
    .card{background:var(--card);border:1px solid var(--line);border-radius:18px;padding:22px;margin:18px 0}
    code{background:#222;border-radius:6px;padding:2px 6px;font-size:.9em}
    #drop{border:2px dashed #39404e;border-radius:16px;padding:34px 18px;text-align:center;transition:.15s;cursor:pointer}
    #drop.hot{border-color:var(--accent);background:rgba(101,209,255,.08)}
    #drop h2{margin:0 0 4px;font-size:20px;font-weight:700}
    #list{list-style:none;padding:0;margin:14px 0 0}
    #list li{padding:10px 0;border-top:1px solid var(--line)}
    .row{display:flex;justify-content:space-between;gap:12px;font-size:15px}
    .name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .bar{height:6px;border-radius:999px;background:#23262f;margin-top:7px;overflow:hidden}
    .fill{height:100%;width:0;background:var(--accent);transition:width .15s}
    .fill.done{background:var(--ok)}.fill.err{background:var(--bad)}
    button{background:var(--accent);color:#04131b;border:0;border-radius:999px;padding:14px 28px;font-weight:700;font-size:17px;cursor:pointer}
    button:disabled{opacity:.45;cursor:default}
    button.ghost{background:transparent;color:var(--accent);border:1px solid var(--accent)}
    #msg{margin-top:14px;font-size:16px;font-weight:600;min-height:22px}
    #msg.ok{color:var(--ok)}#msg.bad{color:var(--bad)}
    .warn{color:#ffd479;font-size:14px;margin-top:8px}
    .specs{color:var(--muted);font-size:13px;margin:10px 0 0;line-height:1.5}
    .specs b{color:var(--fg)}
    .cli{margin:16px 0 0;font-size:15px}
    .cli a{color:var(--accent);text-decoration:none;font-weight:600}
    .cli a:hover{text-decoration:underline}
    </style></head><body>
    <h1>Add a Book to Readalong</h1>
    <p class="muted">Drop in your <code>readalong.json</code> and the audio (<code>.wav</code>), sync (<code>.json</code>)
    and optional cover it references. Readalong keeps just the files the manifest lists.
    Generate these with the <code>readalong</code> CLI.</p>
    <div class="card">
      <div id="drop">
        <h2>Drop files here</h2>
        <p class="muted" style="margin:0">or tap to choose · add more before uploading</p>
        <input id="f" type="file" multiple style="display:none">
      </div>
      <p class="specs">
        <b>Cover art (optional):</b> portrait <b>1000 × 1420 px</b> (5:7), PNG or JPG, max <b>5 MB</b>.
        Reference it from <code>readalong.json</code> with the <code>cover</code> field.
      </p>
      <ul id="list"></ul>
      <div id="warn" class="warn"></div>
      <p style="margin:18px 0 0;display:flex;gap:12px;flex-wrap:wrap">
        <button id="go" disabled>Upload &amp; Import</button>
        <button id="again" class="ghost" style="display:none">Add another book</button>
      </p>
      <div id="msg"></div>
    </div>
    <!-- TODO: placeholder href — point this at the Readalong CLI guide (the
         .claude/skills/readalong-audiobook skill / docs) once it is hosted. -->
    <p class="cli"><a href="https://readalong.app/docs/cli" target="_blank" rel="noopener">Make a book with the Readalong CLI →</a></p>
    <script>
    var fin=document.getElementById('f'),zone=document.getElementById('drop'),
        list=document.getElementById('list'),go=document.getElementById('go'),
        again=document.getElementById('again'),msg=document.getElementById('msg'),
        warn=document.getElementById('warn'),files=[],manifest=null;

    function base(p){return (p||'').split('/').pop();}
    function isManifest(f){return base(f.name).toLowerCase()==='readalong.json';}

    zone.onclick=function(){fin.click()};
    fin.onchange=function(){add(fin.files);fin.value=''};
    ['dragenter','dragover'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.add('hot')})});
    ['dragleave','drop'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.remove('hot')})});
    zone.addEventListener('drop',function(ev){if(ev.dataTransfer)add(ev.dataTransfer.files)});

    function add(fl){
      for(var i=0;i<fl.length;i++){var f=fl[i],k=base(f.name)+':'+f.size;
        if(!files.some(function(x){return (base(x.name)+':'+x.size)===k}))files.push(f);}
      resolve();
    }
    // The manifest is the source of truth: when readalong.json is present, keep only the files
    // it references (dropping any extra folder contents) and flag anything missing before upload.
    function resolve(){
      var man=files.filter(isManifest)[0];
      if(!man){manifest=null;render();return;}
      var r=new FileReader();
      r.onload=function(){
        try{
          var p=JSON.parse(r.result),need=['readalong.json'];
          if(p.cover)need.push(base(p.cover));
          if(p.audio)need.push(base(p.audio));   // v2: one combined audio (timing is inline)
          (p.chapters||[]).forEach(function(c){if(c.audio)need.push(base(c.audio));if(c.sync)need.push(base(c.sync));});
          var want={};need.forEach(function(n){want[n.toLowerCase()]=1});
          var have={};
          // Keep manifest-referenced files, plus any image (so a cover not listed in the
          // manifest still uploads — the app auto-uses a lone image as the artwork).
          files=files.filter(function(f){var b=base(f.name).toLowerCase();if(want[b]){have[b]=1;return true}return /\\.(png|jpe?g|heic|heif|webp)$/.test(b);});
          manifest={title:p.title||'',missing:need.filter(function(n){return !have[n.toLowerCase()]})};
        }catch(e){manifest={error:true}}
        render();
      };
      r.onerror=function(){manifest={error:true};render()};
      r.readAsText(man);
    }
    function fmt(n){return n<1048576?(n/1024).toFixed(0)+' KB':(n/1048576).toFixed(1)+' MB';}
    function render(){
      list.innerHTML='';
      files.forEach(function(f,i){
        var li=document.createElement('li');
        li.innerHTML='<div class="row"><span class="name">'+base(f.name)+'</span><span class="muted">'+fmt(f.size)+'</span></div><div class="bar"><div class="fill" id="fill'+i+'"></div></div>';
        list.appendChild(li);
      });
      var hasManifest=files.some(isManifest),w='';
      if(files.length&&!hasManifest)w='Add the readalong.json manifest — it lists the files this book needs.';
      else if(manifest&&manifest.error)w='Could not read readalong.json — check it is valid JSON.';
      else if(manifest&&manifest.missing&&manifest.missing.length)w='Missing from your selection: '+manifest.missing.join(', ');
      warn.textContent=w;
      go.disabled=files.length===0||!!(manifest&&manifest.missing&&manifest.missing.length);
    }
    function put(f,i){return new Promise(function(res,rej){
      var x=new XMLHttpRequest(),fill=document.getElementById('fill'+i),name=base(f.name);
      x.open('PUT','/file/'+encodeURIComponent(name));
      x.upload.onprogress=function(e){if(e.lengthComputable)fill.style.width=(e.loaded/e.total*100)+'%'};
      x.onload=function(){if(x.status>=200&&x.status<300){fill.style.width='100%';fill.classList.add('done');res();}
        else{fill.classList.add('err');rej(new Error(x.responseText||('upload failed: '+name)));}};
      x.onerror=function(){fill.classList.add('err');rej(new Error('Network error uploading '+name));};
      x.send(f);
    });}
    go.onclick=function(){
      go.disabled=true;msg.className='';msg.textContent='';
      var chain=Promise.resolve();
      files.forEach(function(f,i){chain=chain.then(function(){msg.textContent='Uploading '+base(f.name)+'…';return put(f,i);});});
      chain.then(function(){msg.textContent='Importing…';return fetch('/import',{method:'POST'});})
        .then(function(r){return r.json().catch(function(){return{ok:false,error:'Unexpected server response.'};})})
        .then(function(d){
          if(d.ok){msg.className='ok';msg.textContent='Imported “'+d.title+'” ('+d.chapters+' chapter'+(d.chapters===1?'':'s')+'). It is now in your library.';
            files=[];manifest=null;render();again.style.display='';go.style.display='none';}
          else{msg.className='bad';
            msg.textContent=(d.error||'Import failed.')+(d.missing&&d.missing.length?(' Missing: '+d.missing.join(', ')):'');
            go.disabled=false;}
        })
        .catch(function(e){msg.className='bad';msg.textContent=e.message||'Upload failed.';go.disabled=false;});
    };
    again.onclick=function(){msg.className='';msg.textContent='';again.style.display='none';go.style.display='';go.disabled=true;};
    </script></body></html>
    """

    /// Cover-mode page (issue #5): pick ONE image and upload it as the book's custom cover.
    /// Streams the image with a single PUT /file/<name> (same path as the import uploader); the
    /// app validates + adopts it on receipt, so there's no separate "import" step.
    static let coverPage = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <title>Readalong — Set Cover Art</title>
    <style>
    :root{--bg:#0b0c10;--card:#16181f;--line:#2a2d36;--fg:#f5f5f7;--muted:#a7a7ad;--accent:#65d1ff;--ok:#b6f09c;--bad:#ff8a8a}
    *{box-sizing:border-box}
    body{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;background:var(--bg);color:var(--fg);max-width:680px;margin:0 auto;padding:40px 20px env(safe-area-inset-bottom,20px)}
    h1{font-weight:800;font-size:28px;margin:0 0 6px}
    .muted{color:var(--muted)}
    .card{background:var(--card);border:1px solid var(--line);border-radius:18px;padding:22px;margin:18px 0}
    code{background:#222;border-radius:6px;padding:2px 6px;font-size:.9em}
    #drop{border:2px dashed #39404e;border-radius:16px;padding:34px 18px;text-align:center;transition:.15s;cursor:pointer}
    #drop.hot{border-color:var(--accent);background:rgba(101,209,255,.08)}
    #drop h2{margin:0 0 4px;font-size:20px;font-weight:700}
    #prev{display:none;margin:16px auto 0;max-width:240px;border-radius:14px;border:1px solid var(--line)}
    .row{display:flex;justify-content:space-between;gap:12px;font-size:15px;margin-top:14px}
    .name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .bar{height:6px;border-radius:999px;background:#23262f;margin-top:10px;overflow:hidden}
    .fill{height:100%;width:0;background:var(--accent);transition:width .15s}
    .fill.done{background:var(--ok)}.fill.err{background:var(--bad)}
    button{background:var(--accent);color:#04131b;border:0;border-radius:999px;padding:14px 28px;font-weight:700;font-size:17px;cursor:pointer}
    button:disabled{opacity:.45;cursor:default}
    .specs{color:var(--muted);font-size:13px;margin:10px 0 0;line-height:1.5}
    .specs b{color:var(--fg)}
    #msg{margin-top:14px;font-size:16px;font-weight:600;min-height:22px}
    #msg.ok{color:var(--ok)}#msg.bad{color:var(--bad)}
    </style></head><body>
    <h1>Set Cover Art</h1>
    <p class="muted">Send one image from this device — it becomes the cover for the book you picked on your Apple TV.</p>
    <div class="card">
      <div id="drop">
        <h2>Drop an image here</h2>
        <p class="muted" style="margin:0">or tap to choose a photo</p>
        <input id="f" type="file" accept="image/*" style="display:none">
        <img id="prev" alt="">
      </div>
      <p class="specs"><b>Best results:</b> portrait <b>1000 × 1420 px</b> (5:7), PNG or JPG, max <b>5 MB</b>.</p>
      <div class="row" id="info" style="display:none"><span class="name" id="nm"></span><span class="muted" id="sz"></span></div>
      <div class="bar"><div class="fill" id="fill"></div></div>
      <p style="margin:18px 0 0"><button id="go" disabled>Upload Cover</button></p>
      <div id="msg"></div>
    </div>
    <script>
    var fin=document.getElementById('f'),zone=document.getElementById('drop'),prev=document.getElementById('prev'),
        info=document.getElementById('info'),nm=document.getElementById('nm'),sz=document.getElementById('sz'),
        fill=document.getElementById('fill'),go=document.getElementById('go'),msg=document.getElementById('msg'),
        chosen=null,MAX=5*1024*1024;
    function base(p){return (p||'').split('/').pop();}
    function fmt(n){return n<1048576?(n/1024).toFixed(0)+' KB':(n/1048576).toFixed(1)+' MB';}
    zone.onclick=function(){fin.click()};
    fin.onchange=function(){if(fin.files&&fin.files[0])pick(fin.files[0]);fin.value=''};
    ['dragenter','dragover'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.add('hot')})});
    ['dragleave','drop'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.remove('hot')})});
    zone.addEventListener('drop',function(ev){if(ev.dataTransfer&&ev.dataTransfer.files[0])pick(ev.dataTransfer.files[0])});
    function pick(f){
      msg.className='';msg.textContent='';fill.style.width='0';fill.className='fill';
      if(!/^image\\//.test(f.type)&&!/\\.(png|jpe?g|heic|heif|webp)$/i.test(f.name)){
        msg.className='bad';msg.textContent='That isn’t an image. Choose a PNG or JPG.';chosen=null;go.disabled=true;return;}
      if(f.size>MAX){msg.className='bad';msg.textContent='That image is '+fmt(f.size)+' — covers must be 5 MB or smaller.';chosen=null;go.disabled=true;return;}
      chosen=f;nm.textContent=base(f.name);sz.textContent=fmt(f.size);info.style.display='flex';
      prev.src=URL.createObjectURL(f);prev.style.display='block';go.disabled=false;
    }
    go.onclick=function(){
      if(!chosen)return;go.disabled=true;msg.className='';msg.textContent='Uploading…';
      var x=new XMLHttpRequest(),name=base(chosen.name)||'cover.jpg';
      x.open('PUT','/file/'+encodeURIComponent(name));
      x.upload.onprogress=function(e){if(e.lengthComputable)fill.style.width=(e.loaded/e.total*100)+'%'};
      x.onload=function(){if(x.status>=200&&x.status<300){fill.style.width='100%';fill.classList.add('done');
          msg.className='ok';msg.textContent='Cover sent. It now shows on your Apple TV — you can close this page.';}
        else{fill.classList.add('err');msg.className='bad';msg.textContent=x.responseText||'Upload failed.';go.disabled=false;}};
      x.onerror=function(){fill.classList.add('err');msg.className='bad';msg.textContent='Network error uploading the cover.';go.disabled=false;};
      x.send(chosen);
    };
    </script></body></html>
    """

    /// Voice-sample-mode page (Create tab): pick ONE audio file and upload it as a voice
    /// cloning sample. Streams it with a single PUT /file/<name> (same path as the other
    /// uploaders); the app validates + holds it on receipt and the Voice Lab enrolls it, so
    /// there's no separate "import" step.
    ///
    /// Two ways to provide the sample, both ending in the SAME `PUT /file/<name>` upload:
    ///   * **Record in the browser** (`getUserMedia` + `MediaRecorder`) — a big Record button with a
    ///     live elapsed timer and playback before sending. The recorded blob is uploaded as
    ///     `phone-recording.<ext>` (`.webm`/`.ogg`/`.m4a`/`.wav` chosen from the produced MIME). The
    ///     app's `audioExts` allow-list accepts those containers. Gracefully degrades: if the browser
    ///     lacks `MediaRecorder`/`getUserMedia` the record block hides itself; if the user denies the
    ///     mic, a clear message steers them to the file picker.
    ///   * **Choose an existing file** — the original drag/drop + file-picker path, kept as a fallback.
    static let voiceSamplePage = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <title>Readalong — Voice Sample</title>
    <style>
    :root{--bg:#0b0c10;--card:#16181f;--line:#2a2d36;--fg:#f5f5f7;--muted:#a7a7ad;--accent:#65d1ff;--ok:#b6f09c;--bad:#ff8a8a}
    *{box-sizing:border-box}
    body{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;background:var(--bg);color:var(--fg);max-width:680px;margin:0 auto;padding:40px 20px env(safe-area-inset-bottom,20px)}
    h1{font-weight:800;font-size:28px;margin:0 0 6px}
    h2{font-weight:700;font-size:21px;margin:0 0 6px}
    .muted{color:var(--muted)}
    .card{background:var(--card);border:1px solid var(--line);border-radius:18px;padding:22px;margin:18px 0}
    code{background:#222;border-radius:6px;padding:2px 6px;font-size:.9em}
    /* The script to read aloud, quoted so it reads as a script, not body copy. */
    .script{background:#111726;border:1px solid rgba(101,209,255,.35);border-radius:14px;padding:18px 18px;margin:14px 0 0;font-size:19px;line-height:1.5;white-space:pre-line}
    #drop{border:2px dashed #39404e;border-radius:16px;padding:30px 18px;text-align:center;transition:.15s;cursor:pointer}
    #drop.hot{border-color:var(--accent);background:rgba(101,209,255,.08)}
    #drop h2{margin:0 0 4px;font-size:20px;font-weight:700}
    audio{display:block;margin:16px auto 0;width:100%}
    #recPlayer{display:none}
    #player{display:none}
    .row{display:flex;justify-content:space-between;gap:12px;font-size:15px;margin-top:14px}
    .name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .bar{height:6px;border-radius:999px;background:#23262f;margin-top:10px;overflow:hidden}
    .fill{height:100%;width:0;background:var(--accent);transition:width .15s}
    .fill.done{background:var(--ok)}.fill.err{background:var(--bad)}
    button{background:var(--accent);color:#04131b;border:0;border-radius:999px;padding:15px 30px;font-weight:700;font-size:18px;cursor:pointer}
    button:disabled{opacity:.45;cursor:default}
    button.ghost{background:transparent;color:var(--accent);border:1px solid var(--accent)}
    /* The big primary record control. Full-width, hard to miss, never crowded. */
    .recbtn{width:100%;padding:20px;font-size:21px;display:flex;align-items:center;justify-content:center;gap:12px}
    .recbtn.live{background:var(--bad);color:#1b0606}
    .dot{width:14px;height:14px;border-radius:50%;background:#1b0606}
    .recbtn.live .dot{animation:blink 1s steps(2,start) infinite}
    @keyframes blink{50%{opacity:.25}}
    .timer{font-variant-numeric:tabular-nums;font-feature-settings:"tnum";font-size:34px;font-weight:800;text-align:center;margin:14px 0 0;letter-spacing:1px}
    .actions{display:flex;gap:12px;flex-wrap:wrap;margin-top:16px}
    .actions button{flex:1 1 auto}
    .specs{color:var(--muted);font-size:13px;margin:10px 0 0;line-height:1.5}
    .specs b{color:var(--fg)}
    .warn{color:#ffd479;font-size:14px;margin-top:8px}
    .or{display:flex;align-items:center;gap:14px;color:var(--muted);font-size:14px;font-weight:700;letter-spacing:1px;margin:8px 0 2px}
    .or::before,.or::after{content:"";flex:1;height:1px;background:var(--line)}
    #msg{margin-top:14px;font-size:16px;font-weight:600;min-height:22px}
    #msg.ok{color:var(--ok)}#msg.bad{color:var(--bad)}
    </style></head><body>
    <h1>Clone your voice</h1>
    <p class="muted">Record the voice you want to clone right here — or upload a recording. It becomes a new voice on your Apple TV automatically.</p>

    <div class="card">
      <h2>Read it however you want your book to sound</h2>
      <p class="muted" style="margin:0">Use the tone, pace, and feeling you want for the whole audiobook.</p>
      <div class="script">The harbor was quiet that morning — grey, still, and waiting.
    “Are you sure about this?” she asked, half laughing, half afraid.
    He looked out at the water for a long moment. “I’ve never been more sure of anything in my life.”
    There were three boats left at the dock, and exactly one chance to make it right.</div>
    </div>

    <!-- PRIMARY path: record right here in the browser (getUserMedia + MediaRecorder). Always shown
         (even over plain http where the mic may be blocked) so Record is the obvious first action;
         only fully hidden if the browser lacks the recording APIs entirely. -->
    <div class="card" id="reccard">
      <h2>Record here — the easy way</h2>
      <p class="muted" style="margin:0">Tap the big button, read the passage above, then tap it again to stop. Listen back, then send.</p>
      <!-- Secure-context warning, shown UP FRONT (not only after a failed attempt) because the TV
           serves plain http://<lan-ip> and iOS Safari often blocks the mic there. -->
      <p class="warn" id="httpNote" style="display:none;margin-top:10px">Your browser may block recording over this local <code>http</code> address. If Record doesn’t work, use your phone’s <b>Voice Memos</b> app and upload the file below.</p>
      <div class="timer" id="timer" style="display:none">0:00</div>
      <button class="recbtn" id="rec"><span class="dot"></span><span id="recLabel">Record</span></button>
      <audio id="recPlayer" controls></audio>
      <div class="actions" id="recActions" style="display:none">
        <button id="recUp">Use this recording</button>
        <button id="recRetry" class="ghost">Re-record</button>
      </div>
      <p class="specs"><b>Tip:</b> aim for <b>10–30 seconds</b> of clean, single-speaker speech with no music or background noise.</p>
    </div>

    <div class="or">OR</div>

    <!-- Secondary fallback: upload an existing recording (and the only path on browsers without
         MediaRecorder). -->
    <div class="card">
      <h2 id="fileHeading">Upload a recording instead</h2>
      <div id="drop">
        <h2>Drop an audio file here</h2>
        <p class="muted" style="margin:0">or tap to choose a recording</p>
        <input id="f" type="file" accept="audio/*,.wav,.m4a,.mp3,.aac,.caf" style="display:none">
        <audio id="player" controls></audio>
      </div>
      <p class="specs"><b>Accepted formats:</b> <b>WAV, M4A, MP3, or AAC</b> (also CAF). <b>WAV works best.</b> Mono, 24&nbsp;kHz or higher. Max <b>10&nbsp;MB</b> (about 60 seconds).</p>
      <p class="muted" style="font-size:13px;margin:6px 0 0">A Voice Memos recording (<code>.m4a</code>) is fine to upload.</p>
      <p class="warn">Clone quality depends on a clean sample. Record somewhere quiet and speak naturally.</p>
      <div class="row" id="info" style="display:none"><span class="name" id="nm"></span><span class="muted" id="sz"></span></div>
      <div class="bar"><div class="fill" id="fill"></div></div>
      <p style="margin:18px 0 0"><button id="go" disabled>Upload Sample</button></p>
    </div>
    <div id="msg"></div>
    <script>
    var fin=document.getElementById('f'),zone=document.getElementById('drop'),player=document.getElementById('player'),
        info=document.getElementById('info'),nm=document.getElementById('nm'),sz=document.getElementById('sz'),
        fill=document.getElementById('fill'),go=document.getElementById('go'),msg=document.getElementById('msg'),
        chosen=null,MAX=10*1024*1024;
    function base(p){return (p||'').split('/').pop();}
    function fmt(n){return n<1048576?(n/1024).toFixed(0)+' KB':(n/1048576).toFixed(1)+' MB';}
    function setMsg(t,cls){msg.className=cls||'';msg.textContent=t||'';}

    // ---- File-picker path (fallback / power users) -------------------------------------------
    zone.onclick=function(){fin.click()};
    fin.onchange=function(){if(fin.files&&fin.files[0])pick(fin.files[0]);fin.value=''};
    ['dragenter','dragover'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.add('hot')})});
    ['dragleave','drop'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.remove('hot')})});
    zone.addEventListener('drop',function(ev){if(ev.dataTransfer&&ev.dataTransfer.files[0])pick(ev.dataTransfer.files[0])});
    function pick(f){
      setMsg('');fill.style.width='0';fill.className='fill';
      if(!/^audio\\//.test(f.type)&&!/\\.(wav|m4a|mp3|aac|caf)$/i.test(f.name)){
        setMsg('That isn’t an audio file. Choose a WAV recording.','bad');chosen=null;go.disabled=true;return;}
      if(f.size>MAX){setMsg('That clip is '+fmt(f.size)+' — keep samples under 10 MB.','bad');chosen=null;go.disabled=true;return;}
      chosen=f;nm.textContent=base(f.name);sz.textContent=fmt(f.size);info.style.display='flex';
      player.src=URL.createObjectURL(f);player.style.display='block';go.disabled=false;
    }
    go.onclick=function(){
      if(!chosen)return;go.disabled=true;
      upload(chosen, base(chosen.name)||'sample.wav', function(){go.disabled=false;});
    };

    // ---- Shared upload (used by BOTH the file picker and the in-browser recorder) -------------
    // Streams a Blob/File with a single PUT /file/<name>, the same endpoint the app already accepts.
    function upload(blob,name,onfail){
      setMsg('Uploading…');fill.style.width='0';fill.className='fill';
      var x=new XMLHttpRequest();
      x.open('PUT','/file/'+encodeURIComponent(name));
      x.upload.onprogress=function(e){if(e.lengthComputable)fill.style.width=(e.loaded/e.total*100)+'%'};
      x.onload=function(){
        if(x.status>=200&&x.status<300){
          fill.style.width='100%';fill.classList.add('done');
          setMsg('Sample sent. Your Apple TV is creating the cloned voice — you can close this page.','ok');
        }else{
          fill.classList.add('err');setMsg(x.responseText||'Upload failed.','bad');if(onfail)onfail();
        }};
      x.onerror=function(){fill.classList.add('err');setMsg('Network error uploading the sample.','bad');if(onfail)onfail();};
      x.send(blob);
    }

    // ---- In-browser recording (getUserMedia + MediaRecorder) ---------------------------------
    var reccard=document.getElementById('reccard'),recBtn=document.getElementById('rec'),
        recLabel=document.getElementById('recLabel'),timer=document.getElementById('timer'),
        recPlayer=document.getElementById('recPlayer'),recActions=document.getElementById('recActions'),
        recUp=document.getElementById('recUp'),recRetry=document.getElementById('recRetry'),
        fileHeading=document.getElementById('fileHeading');
    var mediaRec=null,recStream=null,recChunks=[],recBlob=null,recName='phone-recording.webm',
        tStart=0,tInt=null,recording=false;
    var httpNote=document.getElementById('httpNote');
    var canRecord=!!(navigator.mediaDevices&&navigator.mediaDevices.getUserMedia&&window.MediaRecorder);
    if(canRecord){
      // Recorder is the PRIMARY path and shown by default. Over plain http:// on a LAN, most mobile
      // browsers block the mic (getUserMedia needs a secure context). The APIs still exist, so we keep
      // the recorder visible and show the up-front note, still letting the user attempt it (desktop
      // browsers on localhost are treated as secure and work).
      reccard.style.display='';
      fileHeading.textContent='Upload a recording instead';
      if(window.isSecureContext===false&&httpNote){ httpNote.style.display='block'; }
    }else{
      // No MediaRecorder/getUserMedia at all → recording impossible; the file upload is the only path.
      reccard.style.display='none';
      fileHeading.textContent='Upload a recording';
    }

    // Pick a container/extension MediaRecorder will actually produce on this browser. The server's
    // upload allow-list is wav/m4a/mp3/aac/caf and enrollment wants WAV, so we PREFER those — wav if
    // the browser can encode it, else mp4/m4a (Safari/iOS yields this) or aac — and only fall back to
    // webm/ogg (Chrome/Firefox) as a last resort. (The most common phone here is iOS Safari, which
    // produces .m4a — accepted.)
    function pickMime(){
      var c=['audio/wav','audio/mp4','audio/aac','audio/webm','audio/ogg',''];
      for(var i=0;i<c.length;i++){
        if(c[i]===''||(window.MediaRecorder&&MediaRecorder.isTypeSupported&&MediaRecorder.isTypeSupported(c[i])))return c[i];
      }
      return '';
    }
    function extFor(mime){
      if(/wav/.test(mime))return 'wav';
      if(/ogg/.test(mime))return 'ogg';
      if(/mp4|m4a|aac/.test(mime))return 'm4a';
      return 'webm';
    }
    function fmtTime(s){var m=Math.floor(s/60),r=s%60;return m+':'+(r<10?'0':'')+r;}
    function tick(){var s=Math.floor((Date.now()-tStart)/1000);timer.textContent=fmtTime(s);
      if(s>=70){stopRec();}}   // hard cap a touch above 60s so we stay under the 10 MB / ~60s guidance

    recBtn.onclick=function(){ recording?stopRec():startRec(); };

    function startRec(){
      setMsg('');recBlob=null;recChunks=[];recActions.style.display='none';recPlayer.style.display='none';
      navigator.mediaDevices.getUserMedia({audio:true}).then(function(stream){
        recStream=stream;
        var mime=pickMime();
        try{ mediaRec=mime?new MediaRecorder(stream,{mimeType:mime}):new MediaRecorder(stream); }
        catch(e){ mediaRec=new MediaRecorder(stream); }
        recName='phone-recording.'+extFor(mediaRec.mimeType||mime);
        mediaRec.ondataavailable=function(e){if(e.data&&e.data.size)recChunks.push(e.data);};
        mediaRec.onstop=function(){
          stopTracks();
          recBlob=new Blob(recChunks,{type:(mediaRec.mimeType||mime||'audio/webm')});
          recName='phone-recording.'+extFor(recBlob.type);
          recPlayer.src=URL.createObjectURL(recBlob);recPlayer.style.display='block';
          recActions.style.display='flex';
          recUp.disabled = recBlob.size>MAX;
          if(recBlob.size>MAX){setMsg('That recording is '+fmt(recBlob.size)+' — keep it under 10 MB (~60s). Try a shorter take.','bad');}
        };
        mediaRec.start();
        recording=true;
        recBtn.classList.add('live');recLabel.textContent='Stop';
        timer.style.display='block';timer.textContent='0:00';
        tStart=Date.now();tInt=setInterval(tick,250);
      }).catch(function(err){
        // Permission denied, no device, or insecure context: explain and fall back to the file picker.
        var why=(err&&(err.name==='NotAllowedError'||err.name==='SecurityError'))
          ? 'Microphone access was blocked. Allow the mic in your browser, or upload a recording below instead.'
          : (err&&err.name==='NotFoundError')
          ? 'No microphone was found on this device. Upload a recording below instead.'
          : 'Couldn’t start recording on this browser. Upload a recording below instead.';
        setMsg(why,'bad');
      });
    }
    function stopRec(){
      if(mediaRec&&mediaRec.state!=='inactive'){ try{mediaRec.stop();}catch(e){} }
      recording=false;clearInterval(tInt);tInt=null;
      recBtn.classList.remove('live');recLabel.textContent='Record';
    }
    function stopTracks(){ if(recStream){recStream.getTracks().forEach(function(t){t.stop();});recStream=null;} }

    recRetry.onclick=function(){
      recBlob=null;recActions.style.display='none';recPlayer.style.display='none';
      timer.style.display='none';timer.textContent='0:00';setMsg('');
    };
    recUp.onclick=function(){
      if(!recBlob)return;
      if(recBlob.size>MAX){setMsg('That recording is too large — keep it under 10 MB (~60s).','bad');return;}
      recUp.disabled=true;recRetry.disabled=true;
      upload(recBlob, recName, function(){recUp.disabled=false;recRetry.disabled=false;});
    };
    </script></body></html>
    """

    /// Book-source-mode page (Create tab, Phase B): pick ONE .txt or .pdf and upload it as the book
    /// source. Streams it with a single PUT /file/<name> (same path as the other uploaders); the app
    /// validates + holds it on receipt and the Create-a-Book flow parses it (extracting text and
    /// computing the coverage warning), so there's no separate "import" step.
    static let bookSourcePage = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <title>Readalong — Book Source</title>
    <style>
    :root{--bg:#0b0c10;--card:#16181f;--line:#2a2d36;--fg:#f5f5f7;--muted:#a7a7ad;--accent:#65d1ff;--ok:#b6f09c;--bad:#ff8a8a}
    *{box-sizing:border-box}
    body{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;background:var(--bg);color:var(--fg);max-width:680px;margin:0 auto;padding:40px 20px env(safe-area-inset-bottom,20px)}
    h1{font-weight:800;font-size:28px;margin:0 0 6px}
    .muted{color:var(--muted)}
    .card{background:var(--card);border:1px solid var(--line);border-radius:18px;padding:22px;margin:18px 0}
    code{background:#222;border-radius:6px;padding:2px 6px;font-size:.9em}
    #drop{border:2px dashed #39404e;border-radius:16px;padding:34px 18px;text-align:center;transition:.15s;cursor:pointer}
    #drop.hot{border-color:var(--accent);background:rgba(101,209,255,.08)}
    #drop h2{margin:0 0 4px;font-size:20px;font-weight:700}
    .row{display:flex;justify-content:space-between;gap:12px;font-size:15px;margin-top:14px}
    .name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .bar{height:6px;border-radius:999px;background:#23262f;margin-top:10px;overflow:hidden}
    .fill{height:100%;width:0;background:var(--accent);transition:width .15s}
    .fill.done{background:var(--ok)}.fill.err{background:var(--bad)}
    button{background:var(--accent);color:#04131b;border:0;border-radius:999px;padding:14px 28px;font-weight:700;font-size:17px;cursor:pointer}
    button:disabled{opacity:.45;cursor:default}
    .specs{color:var(--muted);font-size:13px;margin:10px 0 0;line-height:1.5}
    .specs b{color:var(--fg)}
    .warn{color:#ffd479;font-size:14px;margin-top:8px}
    #msg{margin-top:14px;font-size:16px;font-weight:600;min-height:22px}
    #msg.ok{color:var(--ok)}#msg.bad{color:var(--bad)}
    </style></head><body>
    <h1>Send a Book to Create</h1>
    <p class="muted">Upload the text you want narrated — a <code>.txt</code> file or a <code>.pdf</code>. It opens in the Create tab on your Apple TV, where you set the title, chapters, and narrator.</p>
    <div class="card">
      <div id="drop">
        <h2>Drop a .txt or .pdf here</h2>
        <p class="muted" style="margin:0">or tap to choose a file</p>
        <input id="f" type="file" accept=".txt,.text,.md,.pdf,text/plain,application/pdf" style="display:none">
      </div>
      <p class="specs"><b>PDF must have selectable text</b> — a scanned/photographed PDF (just images of pages) can’t be narrated, because Readalong doesn’t do OCR. If you can select and copy text in the PDF, you’re good. Max <b>64&nbsp;MB</b>.</p>
      <p class="warn">Tip: if your PDF is a scan, export or re-save it as a text-based PDF, or paste the text into a .txt file.</p>
      <div class="row" id="info" style="display:none"><span class="name" id="nm"></span><span class="muted" id="sz"></span></div>
      <div class="bar"><div class="fill" id="fill"></div></div>
      <p style="margin:18px 0 0"><button id="go" disabled>Upload Source</button></p>
      <div id="msg"></div>
    </div>
    <script>
    var fin=document.getElementById('f'),zone=document.getElementById('drop'),
        info=document.getElementById('info'),nm=document.getElementById('nm'),sz=document.getElementById('sz'),
        fill=document.getElementById('fill'),go=document.getElementById('go'),msg=document.getElementById('msg'),
        chosen=null,MAX=64*1024*1024;
    function base(p){return (p||'').split('/').pop();}
    function fmt(n){return n<1048576?(n/1024).toFixed(0)+' KB':(n/1048576).toFixed(1)+' MB';}
    zone.onclick=function(){fin.click()};
    fin.onchange=function(){if(fin.files&&fin.files[0])pick(fin.files[0]);fin.value=''};
    ['dragenter','dragover'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.add('hot')})});
    ['dragleave','drop'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.remove('hot')})});
    zone.addEventListener('drop',function(ev){if(ev.dataTransfer&&ev.dataTransfer.files[0])pick(ev.dataTransfer.files[0])});
    function pick(f){
      msg.className='';msg.textContent='';fill.style.width='0';fill.className='fill';
      if(!/\\.(txt|text|md|markdown|pdf)$/i.test(f.name)){
        msg.className='bad';msg.textContent='That isn’t a .txt or .pdf. Choose a text file or a PDF.';chosen=null;go.disabled=true;return;}
      if(f.size>MAX){msg.className='bad';msg.textContent='That file is '+fmt(f.size)+' — keep the source under 64 MB.';chosen=null;go.disabled=true;return;}
      chosen=f;nm.textContent=base(f.name);sz.textContent=fmt(f.size);info.style.display='flex';go.disabled=false;
    }
    go.onclick=function(){
      if(!chosen)return;go.disabled=true;msg.className='';msg.textContent='Uploading…';
      var x=new XMLHttpRequest(),name=base(chosen.name)||'book.txt';
      x.open('PUT','/file/'+encodeURIComponent(name));
      x.upload.onprogress=function(e){if(e.lengthComputable)fill.style.width=(e.loaded/e.total*100)+'%'};
      x.onload=function(){if(x.status>=200&&x.status<300){fill.style.width='100%';fill.classList.add('done');
          msg.className='ok';msg.textContent='Sent. Open the Create tab on your Apple TV to set up the book — you can close this page.';}
        else{fill.classList.add('err');msg.className='bad';msg.textContent=x.responseText||'Upload failed.';go.disabled=false;}};
      x.onerror=function(){fill.classList.add('err');msg.className='bad';msg.textContent='Network error uploading the file.';go.disabled=false;};
      x.send(chosen);
    };
    </script></body></html>
    """

    /// API-key-mode page (Create tab): pick the Alibaba Model Studio "API key" CSV export and upload
    /// it. Streams it with a single PUT /file/<name> (same path as the other uploaders); the app
    /// parses it on receipt (pulling the `apiKey` and the workspace `dashScope` endpoint) and stores
    /// the key, so there's no separate "import" step. Sensitive: the page warns it's a real credential
    /// and the file is parsed on-device only — the key is never echoed back or shown here.
    static let apiKeyPage = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <title>Readalong — Upload API Key</title>
    <style>
    :root{--bg:#0b0c10;--card:#16181f;--line:#2a2d36;--fg:#f5f5f7;--muted:#a7a7ad;--accent:#65d1ff;--ok:#b6f09c;--bad:#ff8a8a}
    *{box-sizing:border-box}
    body{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;background:var(--bg);color:var(--fg);max-width:680px;margin:0 auto;padding:40px 20px env(safe-area-inset-bottom,20px)}
    h1{font-weight:800;font-size:28px;margin:0 0 6px}
    .muted{color:var(--muted)}
    .card{background:var(--card);border:1px solid var(--line);border-radius:18px;padding:22px;margin:18px 0}
    code{background:#222;border-radius:6px;padding:2px 6px;font-size:.9em}
    #drop{border:2px dashed #39404e;border-radius:16px;padding:34px 18px;text-align:center;transition:.15s;cursor:pointer}
    #drop.hot{border-color:var(--accent);background:rgba(101,209,255,.08)}
    #drop h2{margin:0 0 4px;font-size:20px;font-weight:700}
    .row{display:flex;justify-content:space-between;gap:12px;font-size:15px;margin-top:14px}
    .name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .bar{height:6px;border-radius:999px;background:#23262f;margin-top:10px;overflow:hidden}
    .fill{height:100%;width:0;background:var(--accent);transition:width .15s}
    .fill.done{background:var(--ok)}.fill.err{background:var(--bad)}
    button{background:var(--accent);color:#04131b;border:0;border-radius:999px;padding:14px 28px;font-weight:700;font-size:17px;cursor:pointer}
    button:disabled{opacity:.45;cursor:default}
    .specs{color:var(--muted);font-size:13px;margin:10px 0 0;line-height:1.5}
    .specs b{color:var(--fg)}
    .warn{color:#ffd479;font-size:14px;margin-top:8px}
    #msg{margin-top:14px;font-size:16px;font-weight:600;min-height:22px}
    #msg.ok{color:var(--ok)}#msg.bad{color:var(--bad)}
    </style></head><body>
    <h1>Upload Your API Key</h1>
    <p class="muted">Send the API-key file you exported from Alibaba Model Studio — the <code>…apiKey-….csv</code>. Readalong reads the key out of it automatically, so you don’t have to type it on your TV.</p>
    <div class="card">
      <div id="drop">
        <h2>Drop your .csv here</h2>
        <p class="muted" style="margin:0">or tap to choose the apiKey CSV</p>
        <input id="f" type="file" accept=".csv,.txt,text/csv,text/plain" style="display:none">
      </div>
      <p class="specs"><b>This is your private API key</b> — it’s read on your Apple TV and stored in its Keychain. It’s never shown here or sent anywhere but DashScope. In Model Studio: <b>API Keys → ⋯ → Export</b> to get the CSV.</p>
      <p class="warn">Only upload a key file you trust, on your own network. Anyone with the key can spend on your DashScope account.</p>
      <div class="row" id="info" style="display:none"><span class="name" id="nm"></span><span class="muted" id="sz"></span></div>
      <div class="bar"><div class="fill" id="fill"></div></div>
      <p style="margin:18px 0 0"><button id="go" disabled>Upload Key File</button></p>
      <div id="msg"></div>
    </div>
    <script>
    var fin=document.getElementById('f'),zone=document.getElementById('drop'),
        info=document.getElementById('info'),nm=document.getElementById('nm'),sz=document.getElementById('sz'),
        fill=document.getElementById('fill'),go=document.getElementById('go'),msg=document.getElementById('msg'),
        chosen=null,MAX=256*1024;
    function base(p){return (p||'').split('/').pop();}
    function fmt(n){return n<1048576?(n/1024).toFixed(0)+' KB':(n/1048576).toFixed(1)+' MB';}
    zone.onclick=function(){fin.click()};
    fin.onchange=function(){if(fin.files&&fin.files[0])pick(fin.files[0]);fin.value=''};
    ['dragenter','dragover'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.add('hot')})});
    ['dragleave','drop'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.remove('hot')})});
    zone.addEventListener('drop',function(ev){if(ev.dataTransfer&&ev.dataTransfer.files[0])pick(ev.dataTransfer.files[0])});
    function pick(f){
      msg.className='';msg.textContent='';fill.style.width='0';fill.className='fill';
      if(!/\\.(csv|txt|text)$/i.test(f.name)){
        msg.className='bad';msg.textContent='That isn’t a .csv. Choose the apiKey CSV from Model Studio.';chosen=null;go.disabled=true;return;}
      if(f.size>MAX){msg.className='bad';msg.textContent='That file is too large to be an API-key CSV.';chosen=null;go.disabled=true;return;}
      chosen=f;nm.textContent=base(f.name);sz.textContent=fmt(f.size);info.style.display='flex';go.disabled=false;
    }
    go.onclick=function(){
      if(!chosen)return;go.disabled=true;msg.className='';msg.textContent='Uploading…';
      var x=new XMLHttpRequest(),name=base(chosen.name)||'apikey.csv';
      x.open('PUT','/file/'+encodeURIComponent(name));
      x.upload.onprogress=function(e){if(e.lengthComputable)fill.style.width=(e.loaded/e.total*100)+'%'};
      x.onload=function(){if(x.status>=200&&x.status<300){fill.style.width='100%';fill.classList.add('done');
          msg.className='ok';msg.textContent='Key file sent. Your Apple TV is setting up Create — you can close this page.';}
        else{fill.classList.add('err');msg.className='bad';msg.textContent=x.responseText||'Upload failed.';go.disabled=false;}};
      x.onerror=function(){fill.classList.add('err');msg.className='bad';msg.textContent='Network error uploading the key file.';go.disabled=false;};
      x.send(chosen);
    };
    </script></body></html>
    """

    /// Download page: a simple list of download links for the staged files. Built per-request
    /// because it reflects the current `downloadFiles`/`downloadTitle`/`downloadKind`. Reuses the LAN
    /// server for handoff — for a voice export (sample WAV + notes JSON) or a generated audiobook
    /// package (per-chapter WAVs + readalong.json).
    private func downloadPage() -> String {
        let safeTitle = downloadTitle
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        // Sort for a stable order (manifest first if present, then the audio).
        // Bytes shown in KB for small files (voice/manifest) and MB for large ones (chapter audio).
        let rows = downloadFiles.keys.sorted().map { name -> String in
            let size = downloadFiles[name]?.count ?? 0
            let sizeStr = size < 1_048_576
                ? String(format: "%.0f KB", Double(size) / 1024)
                : String(format: "%.1f MB", Double(size) / 1_048_576)
            let enc = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            return "<li><a href=\"/file/\(enc)\" download=\"\(name)\">\(name)</a> <span class=\"muted\">\(sizeStr)</span></li>"
        }.joined()
        let pageTitle = downloadKind == .book ? "Download Audiobook" : "Download Voice"
        let intro = downloadKind == .book
            ? "Save the whole audiobook package — the per-chapter audio and <code>readalong.json</code>. Keep it, share it, or drop it into Readalong on another device (the “Add a Book” uploader)."
            : "Save these files to re-create this voice elsewhere — the voice sample and its notes (design prompt + provider voice id)."
        return """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <title>Readalong — \(pageTitle)</title>
        <style>
        :root{--bg:#0b0c10;--card:#16181f;--line:#2a2d36;--fg:#f5f5f7;--muted:#a7a7ad;--accent:#65d1ff}
        *{box-sizing:border-box}
        body{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;background:var(--bg);color:var(--fg);max-width:680px;margin:0 auto;padding:40px 20px env(safe-area-inset-bottom,20px)}
        h1{font-weight:800;font-size:28px;margin:0 0 6px}
        .muted{color:var(--muted)}
        .card{background:var(--card);border:1px solid var(--line);border-radius:18px;padding:22px;margin:18px 0}
        ul{list-style:none;padding:0;margin:0}
        li{padding:14px 0;border-top:1px solid var(--line);display:flex;justify-content:space-between;align-items:center;gap:12px}
        li:first-child{border-top:0}
        a{color:var(--accent);text-decoration:none;font-weight:600;font-size:18px}
        a:hover{text-decoration:underline}
        code{background:#222;border-radius:6px;padding:2px 6px;font-size:.9em}
        </style></head><body>
        <h1>Download “\(safeTitle)”</h1>
        <p class="muted">\(intro)</p>
        <div class="card"><ul>\(rows)</ul></div>
        </body></html>
        """
    }

    /// Best-effort Content-Type for a downloaded file (only the few kinds we serve here).
    private static func contentType(forFileName name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "wav":  return "audio/wav"
        case "json": return "application/json; charset=utf-8"
        case "txt":  return "text/plain; charset=utf-8"
        case "pdf":  return "application/pdf"
        default:     return "application/octet-stream"
        }
    }
}

private final class HTTPConnection {
    let conn: NWConnection
    let server: UploadServer
    let queue: DispatchQueue
    private var buffer = Data()
    private var head: HTTPRequestHead?
    private var responded = false

    // streaming PUT → file (so large WAVs never sit fully in memory)
    private var fileHandle: FileHandle?
    private var fileName: String?
    private var bytesWritten = 0
    private var writeFailed = false
    private var sentContinue = false

    /// Keep this connection alive for its whole lifetime. Nothing else retains it,
    /// so without this the instance would deallocate the moment `start()` returns
    /// and every `[weak self]` callback would no-op. Cleared in `finish()`.
    private var retainSelf: HTTPConnection?

    init(conn: NWConnection, server: UploadServer, queue: DispatchQueue) {
        self.conn = conn; self.server = server; self.queue = queue
    }

    func start() { retainSelf = self; conn.start(queue: queue); receive() }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.onData(data) }
            if self.responded { return }
            if complete || error != nil { self.closeFile(); self.conn.cancel(); self.finish(); return }
            self.receive()
        }
    }

    private func onData(_ data: Data) {
        if fileHandle != nil {                 // streaming body straight to disk
            writeChunk(data)
            return
        }
        buffer.append(data)
        if head == nil, buffer.count > UploadServer.maxHeaderBytes,
           buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            return reply(.text(431, "request header too large"))
        }
        process()
    }

    private func process() {
        guard !responded else { return }
        if head == nil { head = HTTPRequestHead.parse(buffer) }
        guard let h = head else { return }          // headers not complete yet

        // Honour Expect: 100-continue so clients like curl send the body promptly.
        if h.expectContinue, !sentContinue {
            sentContinue = true
            conn.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
        }

        if h.chunked {
            return reply(.text(411, "chunked uploads are not supported — send with a Content-Length"))
        }
        if h.method == "PUT", h.path.hasPrefix("/file/") {
            guard h.contentLength > 0 else {
                return reply(.text(411, "missing Content-Length"))
            }
            guard h.contentLength <= UploadServer.maxFileBytes else {
                return reply(.text(413, "file is too large"))
            }
            return startStreaming(h)
        }
        readBuffered(h)
    }

    private func readBuffered(_ h: HTTPRequestHead) {
        guard !responded, buffer.count - h.headerEnd >= h.contentLength else { return }
        let body = buffer.subdata(in: h.headerEnd..<(h.headerEnd + h.contentLength))
        reply(server.handle(method: h.method, path: h.path, body: body))
    }

    private func startStreaming(_ h: HTTPRequestHead) {
        let safe = h.safeFileName()
        guard !safe.isEmpty else { return reply(.text(400, "bad file name")) }
        fileName = safe
        let dest = server.staging.appendingPathComponent(safe)
        try? FileManager.default.removeItem(at: dest)            // overwrite a prior upload of the same name
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        fileHandle = try? FileHandle(forWritingTo: dest)
        guard fileHandle != nil else { return reply(.text(500, "could not open file for writing")) }
        let pre = buffer.subdata(in: h.headerEnd..<buffer.count)   // body bytes already read with the headers
        buffer = Data()                                            // free the buffer
        if !pre.isEmpty { writeChunk(pre) }
        else if bytesWritten >= h.contentLength { completeStreaming() }
    }

    /// Append a chunk to the open file; on a write error surface 500 (don't lie "ok").
    private func writeChunk(_ data: Data) {
        guard !writeFailed, let fh = fileHandle else { return }
        // Never write past the declared Content-Length: if a client streams more bytes than it
        // promised, trim the overflow so the staged file is exactly the advertised size (a longer
        // file would corrupt a sync.json / API-key CSV with trailing garbage). Once we reach the
        // length we complete and ignore the rest.
        let limit = head?.contentLength ?? 0
        let remaining = max(0, limit - bytesWritten)
        let slice = data.count > remaining ? data.prefix(remaining) : data
        do {
            if !slice.isEmpty { try fh.write(contentsOf: slice) }
            bytesWritten += slice.count
            if bytesWritten >= limit { completeStreaming() }
        } catch {
            writeFailed = true
            closeFile()
            if let n = fileName { try? FileManager.default.removeItem(at: server.staging.appendingPathComponent(n)) }
            reply(.text(500, "could not write file (the device may be out of space)"))
        }
    }

    private func completeStreaming() {
        closeFile()
        if let n = fileName { server.fileReceived(n) }
        reply(.text(200, "ok"))
    }

    private func closeFile() { try? fileHandle?.close(); fileHandle = nil }

    private func reply(_ r: HTTPResponse) {
        guard !responded else { return }
        responded = true
        var head = "HTTP/1.1 \(r.status) \(HTTPResponse.reason(r.status))\r\n"
        head += "Content-Type: \(r.contentType)\r\n"
        head += "Content-Length: \(r.body.count)\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Access-Control-Allow-Methods: GET, PUT, POST, OPTIONS\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8); out.append(r.body)
        conn.send(content: out, completion: .contentProcessed { [weak self] _ in
            self?.conn.cancel(); self?.finish()
        })
    }

    /// Release the self-retain so the connection can deallocate. Idempotent.
    private func finish() { retainSelf = nil }
}
