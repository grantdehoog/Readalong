import Foundation
import XCTest
@testable import Readalong

/// Builders for Readalong import packages used across the test suite.
enum TestPackage {
    /// A valid sync file with two timed segments.
    static let validSync = Data("""
    {"duration":1.5,"segments":[{"start":0.0,"end":0.8,"text":"Hello there."},{"start":0.8,"end":1.5,"text":"A second line."}]}
    """.utf8)
    static let emptySync = Data(#"{"duration":1.0,"segments":[]}"#.utf8)
    static let fakeWav = Data("RIFF----not-a-real-wav-but-some-bytes".utf8)
    static let fakeCover = Data("not-a-real-jpeg-just-bytes".utf8)
    /// A cover just over the 5 MB import cap, to exercise the size guard.
    static let oversizedCover = Data(count: UploadServer.maxCoverBytes + 1)

    /// A readalong.json manifest as a dictionary (serialized to JSON by the helpers).
    static func manifest(title: String = "Test Book",
                         author: String = "Tester",
                         model: String = "Kokoro 82M",
                         voice: String = "Test voice",
                         cover: String? = "cover.jpg",
                         chapters: [[String: String]] = [["title": "Chapter 1", "audio": "ch0.wav", "sync": "ch0.sync.json"]]) -> [String: Any] {
        var m: [String: Any] = [
            "schema": "readalong/1", "title": title, "author": author,
            "model": model, "voice": voice, "chapters": chapters,
        ]
        if let cover { m["cover"] = cover }
        return m
    }

    /// The default set of media files that matches `manifest()`.
    static var defaultFiles: [String: Data] {
        ["ch0.wav": fakeWav, "ch0.sync.json": validSync, "cover.jpg": fakeCover]
    }

    /// A self-contained v2 manifest: one combined audio + inline per-chapter
    /// segments (0-based) with a `start` offset into that audio.
    static func manifestV2(title: String = "Test Book V2",
                           audio: String = "book.wav") -> [String: Any] {
        [
            "schema": "readalong/2", "title": title, "author": "Tester",
            "model": "Qwen3-TTS 1.7B VoiceDesign", "voice": "Warm narrator",
            "accent": "#65D1FF", "audio": audio, "duration": 3.0,
            "chapters": [
                ["title": "Chapter 1", "start": 0.0, "duration": 1.5,
                 "segments": [["start": 0.0, "end": 0.8, "text": "Hello there."],
                              ["start": 0.8, "end": 1.5, "text": "A second line."]]],
                ["title": "Chapter 2", "start": 1.5, "duration": 1.5,
                 "segments": [["start": 0.0, "end": 0.7, "text": "Chapter two opens."],
                              ["start": 0.7, "end": 1.5, "text": "And it continues."]]],
            ],
        ]
    }

    /// Media for a v2 package — just the one combined audio.
    static var v2Files: [String: Data] { ["book.wav": fakeWav] }
}

/// XCTestCase base that creates temp staging folders and cleans up any books
/// it installs into Application Support.
class ReadalongTestCase: XCTestCase {
    private var tempDirs: [URL] = []
    private var importedBookIDs: [String] = []

    /// Build a staging directory containing a readalong.json + media files.
    /// - `manifest`: serialized to readalong.json (nil omits it entirely).
    /// - `rawManifest`: literal bytes for readalong.json (for malformed-JSON tests); overrides `manifest`.
    /// - `files`: media written verbatim by name.
    func makeStaging(manifest: [String: Any]? = TestPackage.manifest(),
                     rawManifest: Data? = nil,
                     files: [String: Data] = TestPackage.defaultFiles) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ratest-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        if let rawManifest {
            try! rawManifest.write(to: dir.appendingPathComponent("readalong.json"))
        } else if let manifest {
            try! JSONSerialization.data(withJSONObject: manifest)
                .write(to: dir.appendingPathComponent("readalong.json"))
        }
        for (name, data) in files {
            try! data.write(to: dir.appendingPathComponent(name))
        }
        return dir
    }

    /// Register an imported book so its on-disk folder is removed in tearDown.
    func track(_ book: Book) { importedBookIDs.append(book.id) }

    override func tearDown() {
        for id in importedBookIDs { ImportedBooks.delete(bookId: id) }
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        importedBookIDs = []
        tempDirs = []
        super.tearDown()
    }
}
