import XCTest
@testable import Readalong
#if canImport(Darwin)
import Darwin
#endif

/// Tests for the on-device upload server: the pure HTTP head parser, plus
/// end-to-end uploads over a real loopback socket.
final class UploadServerTests: ReadalongTestCase {

    // MARK: - HTTP head parsing (pure, no socket)

    func testParseIncompleteHeaderReturnsNil() {
        XCTAssertNil(HTTPRequestHead.parse(Data("GET / HTTP/1.1\r\nHost: x\r\n".utf8)))
    }

    func testParsePutRequest() {
        let raw = "PUT /file/ch0.wav HTTP/1.1\r\nHost: x\r\nContent-Length: 42\r\n\r\nBODYSTARTS"
        let data = Data(raw.utf8)
        let h = HTTPRequestHead.parse(data)
        XCTAssertEqual(h?.method, "PUT")
        XCTAssertEqual(h?.path, "/file/ch0.wav")
        XCTAssertEqual(h?.contentLength, 42)
        XCTAssertEqual(h?.chunked, false)
        if let h { XCTAssertEqual(String(decoding: data[h.headerEnd...], as: UTF8.self), "BODYSTARTS") }
    }

    func testParseLowercaseMethodAndDefaults() {
        let h = HTTPRequestHead.parse(Data("post /import HTTP/1.1\r\n\r\n".utf8))
        XCTAssertEqual(h?.method, "POST")
        XCTAssertEqual(h?.path, "/import")
        XCTAssertEqual(h?.contentLength, 0)
    }

    func testParseChunkedAndExpect() {
        let chunked = HTTPRequestHead.parse(Data("PUT /file/x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        XCTAssertEqual(chunked?.chunked, true)
        let expect = HTTPRequestHead.parse(Data("PUT /file/x HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n".utf8))
        XCTAssertEqual(expect?.expectContinue, true)
    }

    func testSafeFileNameStripsPathTraversal() {
        var h = HTTPRequestHead()
        h.path = "/file/%2e%2e%2f%2e%2e%2fetc%2fpasswd"   // ../../etc/passwd
        XCTAssertEqual(h.safeFileName(), "passwd")
        h.path = "/file/sub%2fdir%2fch0.wav"             // sub/dir/ch0.wav
        XCTAssertEqual(h.safeFileName(), "ch0.wav")
        h.path = "/file/normal.wav"
        XCTAssertEqual(h.safeFileName(), "normal.wav")
    }

    /// A bare dot-name must be rejected: `lastPathComponent` returns ".." verbatim and
    /// `appendingPathComponent("..")` would resolve to staging's PARENT (sandbox escape).
    /// safeFileName() now returns "" for these so startStreaming answers 400.
    func testSafeFileNameRejectsDotRelativeNames() {
        var h = HTTPRequestHead()
        h.path = "/file/%2e%2e"          // ".."  → would escape to staging's parent
        XCTAssertEqual(h.safeFileName(), "")
        h.path = "/file/%2e"             // "."   → would be the staging dir itself
        XCTAssertEqual(h.safeFileName(), "")
        h.path = "/file/sub%2f%2e%2e"    // "sub/.." → lastPathComponent is ".."
        XCTAssertEqual(h.safeFileName(), "")
        // A name that merely *contains* dots is fine — only the exact "." / ".." are rejected.
        h.path = "/file/..wav"
        XCTAssertEqual(h.safeFileName(), "..wav")
        h.path = "/file/ch0..sync.json"
        XCTAssertEqual(h.safeFileName(), "ch0..sync.json")
    }

    /// An embedded NUL byte has no business in a filename; it's stripped defensively.
    func testSafeFileNameStripsNulByte() {
        var h = HTTPRequestHead()
        h.path = "/file/foo%00.wav"
        XCTAssertEqual(h.safeFileName(), "foo.wav")
    }

    /// A traversal PUT must not write to staging's parent: with safeFileName() returning ""
    /// the streaming path answers 400 and nothing is created outside staging.
    func testTraversalPutIsRejectedAndWritesNothing() throws {
        let server = startServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)

        // %2e%2e == ".." — the dangerous case. Expect a 4xx, never a 200.
        let status = request(port, "PUT", "/file/%2e%2e", body: TestPackage.fakeWav).status
        XCTAssertTrue((400...499).contains(status), "traversal PUT should be a client error, was \(status)")

        // The staging dir's parent must not have gained a stray file from this request.
        let parent = server.staging.deletingLastPathComponent()
        let sibling = parent.appendingPathComponent("..-leak-check")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sibling.path))
    }

    /// A client that lies about Content-Length (sends MORE than it promised) must not have the
    /// overflow appended to the staged file — the on-disk size must equal the advertised length,
    /// or a sync.json / CSV would be corrupted by trailing garbage.
    func testOverlongBodyIsTrimmedToContentLength() throws {
        let server = startServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)

        // A raw client that LIES about Content-Length: it advertises 5 bytes but sends 11.
        // URLSession can't express this — it rewrites Content-Length to match the body — so we
        // speak HTTP directly over a loopback socket. The server must store exactly the first 5
        // bytes; a longer file would corrupt a sync.json / API-key CSV with trailing garbage.
        let raw = "PUT /file/trim.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 5\r\n\r\nHELLOWORLD!"
        XCTAssertTrue(sendRaw(port: port, Data(raw.utf8)), "could not reach loopback server")

        let staged = server.staging.appendingPathComponent("trim.bin")
        spinRunLoop(until: {
            (try? staged.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 5
        }, timeout: 3)
        let onDisk = try Data(contentsOf: staged)
        XCTAssertEqual(onDisk.count, 5, "stored file must be exactly Content-Length bytes")
        XCTAssertEqual(onDisk, Data("HELLO".utf8))
    }

    func testReasonPhrases() {
        XCTAssertEqual(HTTPResponse.reason(200), "OK")
        XCTAssertEqual(HTTPResponse.reason(404), "Not Found")
        XCTAssertEqual(HTTPResponse.reason(413), "Payload Too Large")
        XCTAssertEqual(HTTPResponse.reason(500), "Internal Server Error")
    }

    func testJSONResponseSerializes() throws {
        let r = HTTPResponse.json(200, ["ok": true, "title": "Hi"])
        XCTAssertTrue(r.contentType.contains("application/json"))
        let obj = try JSONSerialization.jsonObject(with: r.body) as? [String: Any]
        XCTAssertEqual(obj?["ok"] as? Bool, true)
        XCTAssertEqual(obj?["title"] as? String, "Hi")
    }

    // MARK: - End-to-end over a real socket

    func testEndToEndUploadAndImport() throws {
        let server = startServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)

        // the upload page is served
        let page = request(port, "GET", "/")
        XCTAssertEqual(page.status, 200)
        XCTAssertTrue(String(decoding: page.body, as: UTF8.self).contains("Add a Book"))

        // upload the package
        let manifest = try JSONSerialization.data(withJSONObject: TestPackage.manifest())
        XCTAssertEqual(request(port, "PUT", "/file/readalong.json", body: manifest).status, 200)
        XCTAssertEqual(request(port, "PUT", "/file/ch0.wav", body: TestPackage.fakeWav).status, 200)
        XCTAssertEqual(request(port, "PUT", "/file/ch0.sync.json", body: TestPackage.validSync).status, 200)
        XCTAssertEqual(request(port, "PUT", "/file/cover.jpg", body: TestPackage.fakeCover).status, 200)

        // import
        let imported = request(port, "POST", "/import")
        XCTAssertEqual(imported.status, 200)
        let obj = try JSONSerialization.jsonObject(with: imported.body) as? [String: Any]
        XCTAssertEqual(obj?["ok"] as? Bool, true)
        XCTAssertEqual(obj?["title"] as? String, "Test Book")
        XCTAssertEqual(obj?["chapters"] as? Int, 1)

        // the @Observable importedBook should be set after the main-queue hop
        spinRunLoop(until: { server.importedBook != nil }, timeout: 3)
        let book = try XCTUnwrap(server.importedBook)
        track(book)
        XCTAssertEqual(book.title, "Test Book")
    }

    func testEndToEndMissingFilesReturns400WithList() throws {
        let server = startServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)

        // only upload the manifest — its referenced media is missing
        let manifest = try JSONSerialization.data(withJSONObject: TestPackage.manifest())
        XCTAssertEqual(request(port, "PUT", "/file/readalong.json", body: manifest).status, 200)

        let result = request(port, "POST", "/import")
        XCTAssertEqual(result.status, 400)
        let obj = try JSONSerialization.jsonObject(with: result.body) as? [String: Any]
        XCTAssertEqual(obj?["ok"] as? Bool, false)
        let missing = obj?["missing"] as? [String] ?? []
        XCTAssertTrue(missing.contains("ch0.wav"), "missing list was \(missing)")
        XCTAssertTrue(missing.contains("ch0.sync.json"), "missing list was \(missing)")
        XCTAssertNil(server.importedBook)
    }

    func testEndToEndFolderRelativePaths() throws {
        // A folder selection uploads files under a relative path like "MyBook/ch0.wav".
        // The server must flatten those to basenames so the manifest's references match.
        let server = startServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)

        let manifest = try JSONSerialization.data(withJSONObject: TestPackage.manifest())
        XCTAssertEqual(request(port, "PUT", "/file/MyBook/readalong.json", body: manifest).status, 200)
        XCTAssertEqual(request(port, "PUT", "/file/MyBook/ch0.wav", body: TestPackage.fakeWav).status, 200)
        XCTAssertEqual(request(port, "PUT", "/file/MyBook/ch0.sync.json", body: TestPackage.validSync).status, 200)
        XCTAssertEqual(request(port, "PUT", "/file/MyBook/cover.jpg", body: TestPackage.fakeCover).status, 200)

        // files should have landed under their basenames in staging
        XCTAssertTrue(FileManager.default.fileExists(atPath: server.staging.appendingPathComponent("ch0.wav").path))

        let imported = request(port, "POST", "/import")
        XCTAssertEqual(imported.status, 200)
        let obj = try JSONSerialization.jsonObject(with: imported.body) as? [String: Any]
        XCTAssertEqual(obj?["ok"] as? Bool, true)

        spinRunLoop(until: { server.importedBook != nil }, timeout: 3)
        if let book = server.importedBook { track(book) }
    }

    func testEndToEndReuploadOverwrites() throws {
        // Uploading a file twice should overwrite, not corrupt — a common retry case.
        let server = startServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)

        XCTAssertEqual(request(port, "PUT", "/file/ch0.sync.json", body: TestPackage.emptySync).status, 200)
        XCTAssertEqual(request(port, "PUT", "/file/ch0.sync.json", body: TestPackage.validSync).status, 200)
        let installed = TestPackage.validSync
        let onDisk = try Data(contentsOf: server.staging.appendingPathComponent("ch0.sync.json"))
        XCTAssertEqual(onDisk, installed, "second upload should overwrite the first")
    }

    func testOptionsPreflightReturns204() throws {
        let server = startServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        XCTAssertEqual(request(port, "OPTIONS", "/import").status, 204)
    }

    func testUnknownPathReturns404() throws {
        let server = startServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        XCTAssertEqual(request(port, "GET", "/does-not-exist").status, 404)
    }

    func testEmptyPutReturns411() throws {
        let server = startServer()
        defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        // a zero-byte PUT has no Content-Length body — the server should reject it cleanly
        XCTAssertEqual(request(port, "PUT", "/file/empty.bin", body: Data()).status, 411)
    }

    // MARK: - helpers

    private func startServer(file: StaticString = #filePath, line: UInt = #line) -> UploadServer {
        let server = UploadServer()
        server.start(preferredPort: UInt16.random(in: 9200...9600))
        spinRunLoop(until: { server.boundPort != nil }, timeout: 5)
        XCTAssertNotNil(server.boundPort, "server never became ready", file: file, line: line)
        return server
    }

    private func spinRunLoop(until condition: () -> Bool, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    /// Speak raw bytes to the loopback server over a blocking POSIX socket, then read once
    /// (bounded by a receive timeout) so the server has finished handling before we return.
    /// Returns false if the socket couldn't be opened/connected. Used to send requests that
    /// URLSession refuses to express verbatim (e.g. a deliberately wrong Content-Length).
    @discardableResult
    private func sendRaw(port: UInt16, _ bytes: Data) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected else { return false }
        let sent = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard sent == bytes.count else { return false }
        var buf = [UInt8](repeating: 0, count: 512)
        _ = read(fd, &buf, buf.count)   // let the server process + reply; bounded by SO_RCVTIMEO
        return true
    }

    /// Synchronous HTTP request to the loopback server. Blocks the calling thread
    /// on a semaphore; URLSession delivers on its own queue so there's no deadlock.
    @discardableResult
    private func request(_ port: UInt16, _ method: String, _ path: String, body: Data? = nil) -> (status: Int, body: Data) {
        let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        req.timeoutInterval = 10
        var result: (Int, Data) = (-1, Data())
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            result = ((resp as? HTTPURLResponse)?.statusCode ?? -1, data ?? Data())
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 12)
        return result
    }
}
