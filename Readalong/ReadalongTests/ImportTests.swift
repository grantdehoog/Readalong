import XCTest
@testable import Readalong

/// Tests for `ImportedBooks.installFromStaging` — the heart of the Wi-Fi import:
/// validating a readalong.json package and installing it into the library.
final class ImportTests: ReadalongTestCase {

    func testInstallHappyPath() throws {
        let staging = makeStaging()
        let book = try ImportedBooks.installFromStaging(staging)
        track(book)

        XCTAssertEqual(book.title, "Test Book")
        XCTAssertEqual(book.author, "Tester")
        XCTAssertEqual(book.model, "Kokoro 82M")
        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].segments.count, 2)
        XCTAssertTrue(book.isImported)

        // staging is cleared after a successful install
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: staging.path)
        XCTAssertTrue(leftovers.isEmpty, "staging should be empty after import, found \(leftovers)")

        // and the book is discoverable on a fresh load
        XCTAssertTrue(ImportedBooks.loadAll().contains { $0.id == book.id })
    }

    func testCoverIsOptional() throws {
        let staging = makeStaging(manifest: TestPackage.manifest(cover: nil),
                                  files: ["ch0.wav": TestPackage.fakeWav,
                                          "ch0.sync.json": TestPackage.validSync])
        let book = try ImportedBooks.installFromStaging(staging)
        track(book)
        XCTAssertEqual(book.title, "Test Book")
        XCTAssertNil(book.coverURL)
    }

    func testCoverIsImportedToCoverURL() throws {
        let book = try ImportedBooks.installFromStaging(makeStaging())  // default manifest references cover.jpg
        track(book)
        let url = try XCTUnwrap(book.coverURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "the referenced cover should be copied into the book folder")
    }

    func testOversizedCoverIsRejected() {
        let staging = makeStaging(files: ["ch0.wav": TestPackage.fakeWav,
                                          "ch0.sync.json": TestPackage.validSync,
                                          "cover.jpg": TestPackage.oversizedCover])
        let before = ImportedBooks.loadAll().count
        assertImportError(staging) { if case .invalid = $0 { return true }; return false }
        XCTAssertEqual(ImportedBooks.loadAll().count, before,
                       "a rejected oversized cover must not leave a half-installed book")
    }

    func testLoneImageAutoUsedAsCover() throws {
        // No cover named in the manifest, but a single image was uploaded → adopt it (issue #8).
        let staging = makeStaging(manifest: TestPackage.manifest(cover: nil),
                                  files: ["ch0.wav": TestPackage.fakeWav,
                                          "ch0.sync.json": TestPackage.validSync,
                                          "art.png": TestPackage.fakeCover])
        let book = try ImportedBooks.installFromStaging(staging)
        track(book)
        let url = try XCTUnwrap(book.coverURL, "a lone uploaded image should be auto-used as the cover")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testMultipleImagesNotAutoPicked() throws {
        // Ambiguous (two images, none named) → don't guess.
        let staging = makeStaging(manifest: TestPackage.manifest(cover: nil),
                                  files: ["ch0.wav": TestPackage.fakeWav, "ch0.sync.json": TestPackage.validSync,
                                          "a.png": TestPackage.fakeCover, "b.jpg": TestPackage.fakeCover])
        let book = try ImportedBooks.installFromStaging(staging)
        track(book)
        XCTAssertNil(book.coverURL)
    }

    func testMultipleChapters() throws {
        let chapters = [
            ["title": "One", "audio": "a.wav", "sync": "a.json"],
            ["title": "Two", "audio": "b.wav", "sync": "b.json"],
        ]
        let staging = makeStaging(manifest: TestPackage.manifest(cover: nil, chapters: chapters),
                                  files: ["a.wav": TestPackage.fakeWav, "a.json": TestPackage.validSync,
                                          "b.wav": TestPackage.fakeWav, "b.json": TestPackage.validSync])
        let book = try ImportedBooks.installFromStaging(staging)
        track(book)
        XCTAssertEqual(book.chapters.map(\.title), ["One", "Two"])
        XCTAssertTrue(book.hasChapters)
    }

    // MARK: - v2 self-contained packages (one audio + inline timing)

    func testInstallV2SelfContained() throws {
        let staging = makeStaging(manifest: TestPackage.manifestV2(), files: TestPackage.v2Files)
        let book = try ImportedBooks.installFromStaging(staging)
        track(book)

        XCTAssertEqual(book.chapters.map(\.title), ["Chapter 1", "Chapter 2"])
        // every chapter shares one combined audio file
        XCTAssertEqual(Set(book.chapters.compactMap { $0.audioURL }).count, 1)
        // chapter offsets into that file are preserved
        XCTAssertEqual(book.chapters[0].audioStart, 0.0, accuracy: 0.001)
        XCTAssertEqual(book.chapters[1].audioStart, 1.5, accuracy: 0.001)
        // timing is inline (0-based within each chapter)
        XCTAssertEqual(book.chapters[0].segments.count, 2)
        XCTAssertEqual(book.chapters[1].segments.first?.start ?? -1, 0.0, accuracy: 0.001)
        // survives a fresh load from disk
        XCTAssertTrue(ImportedBooks.loadAll().contains { $0.id == book.id })
    }

    func testV2MissingAudioReported() {
        let staging = makeStaging(manifest: TestPackage.manifestV2(), files: [:])  // no book.wav
        assertImportError(staging) {
            guard case let .missingFiles(names) = $0 else { return false }
            return names.contains("book.wav")
        }
    }

    // MARK: - Graceful error handling

    func testMissingManifestThrows() {
        let staging = makeStaging(manifest: nil)
        assertImportError(staging) { if case .missingManifest = $0 { return true }; return false }
    }

    func testMalformedManifestThrows() {
        let staging = makeStaging(rawManifest: Data("this is not json {".utf8))
        assertImportError(staging) { if case .badManifest = $0 { return true }; return false }
    }

    func testEmptyTitleThrows() {
        let staging = makeStaging(manifest: TestPackage.manifest(title: "   "))
        assertImportError(staging) { if case .invalid = $0 { return true }; return false }
    }

    func testNoChaptersThrows() {
        let staging = makeStaging(manifest: TestPackage.manifest(chapters: []))
        assertImportError(staging) { if case .invalid = $0 { return true }; return false }
    }

    func testMissingReferencedFilesAreReported() {
        // ship only the manifest + cover; the audio and sync are missing
        let staging = makeStaging(files: ["cover.jpg": TestPackage.fakeCover])
        assertImportError(staging) {
            guard case let .missingFiles(names) = $0 else { return false }
            return names.contains("ch0.wav") && names.contains("ch0.sync.json")
        }
    }

    func testSyncWithNoSegmentsThrowsAndLeavesNoBook() {
        let before = ImportedBooks.loadAll().count
        let staging = makeStaging(files: ["ch0.wav": TestPackage.fakeWav,
                                          "ch0.sync.json": TestPackage.emptySync,
                                          "cover.jpg": TestPackage.fakeCover])
        assertImportError(staging) { if case .invalid = $0 { return true }; return false }
        // a failed import must not leave a half-installed book folder behind
        XCTAssertEqual(ImportedBooks.loadAll().count, before)
    }

    // MARK: - helper

    private func assertImportError(_ staging: URL,
                                   _ matches: (ImportedBooks.ImportError) -> Bool,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ImportedBooks.installFromStaging(staging), file: file, line: line) { err in
            guard let e = err as? ImportedBooks.ImportError else {
                return XCTFail("expected ImportError, got \(err)", file: file, line: line)
            }
            XCTAssertTrue(matches(e), "unexpected ImportError: \(e)", file: file, line: line)
        }
    }
}
