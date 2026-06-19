import XCTest
@testable import Readalong

/// Pure (no-network) tests for the custom cover-art store (issue #5). These exercise the exact
/// round-trip the Wi-Fi upload relies on: `setImage` copies an uploaded file into the covers dir,
/// and `imageURL(for:)` must rebuild a path to a file that EXISTS on the next read — plus the
/// precedence the renderer (`CoverView`) depends on: custom image > palette > none.
final class CoverStoreTests: ReadalongTestCase {
    private var prevDefaults: UserDefaults!
    private let bookId = "import-test-cover-book"

    override func setUp() {
        super.setUp()
        // Point the store at a scratch suite so we never touch the user's real overrides.
        prevDefaults = CoverStore.defaults
        CoverStore.defaults = UserDefaults(suiteName: "coverstore.tests.\(UUID().uuidString)")!
    }

    override func tearDown() {
        // Remove any image file we created, then restore the real suite.
        CoverStore.clear(for: bookId)
        CoverStore.defaults = prevDefaults
        super.tearDown()
    }

    /// Build a throwaway "uploaded" image file in a temp dir (1×1 PNG) to feed `setImage`.
    private func makeUploadedImage(ext: String = "png") -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("covertest-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("upload.\(ext)")
        // A minimal valid 1×1 PNG (so the bytes are a real image, like the upload validator expects).
        let png = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!
        try! png.write(to: url)
        return url
    }

    // MARK: - The core round-trip (the bug we're fixing)

    /// `setImage` then `imageURL(for:)` must return a path to a file that EXISTS — i.e. the image is
    /// copied to a persistent location under the covers dir and the filename round-trips. This is the
    /// heart of "uploaded image doesn't display": if this fails, `CoverView` renders nothing custom.
    func testSetImageThenImageURLPointsToExistingFile() {
        let upload = makeUploadedImage()
        XCTAssertNil(CoverStore.imageURL(for: bookId), "no override before upload")

        XCTAssertTrue(CoverStore.setImage(bookId: bookId, url: upload), "setImage should succeed")

        guard let resolved = CoverStore.imageURL(for: bookId) else {
            return XCTFail("imageURL returned nil right after setImage")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolved.path),
                      "resolved cover path must point to a file that exists on disk")
        XCTAssertTrue(resolved.path.contains("Readalong/Covers"),
                      "cover must live under the covers dir, not a temp/staging path")
        // And it must round-trip stably (same path on a second read), so a redraw re-loads it.
        XCTAssertEqual(CoverStore.imageURL(for: bookId)?.path, resolved.path)
        // The copied file must actually decode as an image (not just exist).
        XCTAssertNotNil(UIImage(contentsOfFile: resolved.path))
    }

    /// The copied file must survive the SOURCE being deleted (it's a copy, not a reference to the
    /// upload server's temp staging dir, which is removed when the upload sheet closes).
    func testCoverSurvivesSourceDeletion() {
        let upload = makeUploadedImage()
        XCTAssertTrue(CoverStore.setImage(bookId: bookId, url: upload))
        try? FileManager.default.removeItem(at: upload.deletingLastPathComponent())   // staging gone
        let resolved = CoverStore.imageURL(for: bookId)
        XCTAssertNotNil(resolved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolved!.path))
    }

    // MARK: - Precedence: image > palette > none

    func testImagePrecedenceOverPalette() {
        CoverStore.set(.presets[1], for: bookId)                 // palette first
        XCTAssertNotNil(CoverStore.override(for: bookId))

        let upload = makeUploadedImage()
        XCTAssertTrue(CoverStore.setImage(bookId: bookId, url: upload))
        // Adopting an image must clear the palette so the two never fight (image wins).
        XCTAssertNil(CoverStore.override(for: bookId), "palette should be cleared once an image is set")
        XCTAssertNotNil(CoverStore.imageURL(for: bookId))
    }

    func testChoosingPaletteClearsImage() {
        let upload = makeUploadedImage()
        XCTAssertTrue(CoverStore.setImage(bookId: bookId, url: upload))
        CoverStore.set(.presets[2], for: bookId)                 // palette now wins
        XCTAssertNil(CoverStore.imageURL(for: bookId), "image should be cleared once a palette is chosen")
        XCTAssertEqual(CoverStore.override(for: bookId)?.id, CoverPalette.presets[2].id)
    }

    func testClearRemovesImageAndFile() {
        let upload = makeUploadedImage()
        XCTAssertTrue(CoverStore.setImage(bookId: bookId, url: upload))
        let path = CoverStore.imageURL(for: bookId)!.path

        CoverStore.clear(for: bookId)
        XCTAssertNil(CoverStore.imageURL(for: bookId), "no override after clear")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "image file should be deleted on clear")
    }

    /// Re-uploading must not leave the old file behind, and must point at the NEW one.
    func testReuploadReplacesPreviousImage() {
        XCTAssertTrue(CoverStore.setImage(bookId: bookId, url: makeUploadedImage()))
        let first = CoverStore.imageURL(for: bookId)!.path

        XCTAssertTrue(CoverStore.setImage(bookId: bookId, url: makeUploadedImage()))
        let second = CoverStore.imageURL(for: bookId)!.path

        XCTAssertNotEqual(first, second, "re-upload should use a fresh filename (busts cached image)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first), "old cover file should be removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second))
    }

    /// `didChange` must fire after `setImage` so the library/reader/picker refresh.
    func testSetImagePostsDidChange() {
        let exp = expectation(forNotification: CoverStore.didChange, object: nil, handler: nil)
        XCTAssertTrue(CoverStore.setImage(bookId: bookId, url: makeUploadedImage()))
        wait(for: [exp], timeout: 1.0)
    }

    // MARK: - The bytes-based path (what the Wi-Fi upload now uses — race-free adoption)

    /// Adopting from in-memory bytes (no source file) must round-trip to an existing, decodable
    /// file. This is the path the upload server uses so a deleted staging dir can't break it.
    func testSetImageFromDataRoundTrips() {
        let png = try! Data(contentsOf: makeUploadedImage())
        XCTAssertTrue(CoverStore.setImage(bookId: bookId, data: png, ext: "png"))
        guard let resolved = CoverStore.imageURL(for: bookId) else {
            return XCTFail("imageURL nil after data-based setImage")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolved.path))
        XCTAssertEqual(resolved.pathExtension, "png")
        XCTAssertNotNil(UIImage(contentsOfFile: resolved.path))
    }

    /// `reselectImage` re-asserts an existing image (clears any stray palette, notifies) and is a
    /// no-op when there's nothing to re-select.
    func testReselectImage() {
        XCTAssertFalse(CoverStore.reselectImage(for: bookId), "no-op with no stored image")
        XCTAssertTrue(CoverStore.setImage(bookId: bookId, url: makeUploadedImage()))
        XCTAssertTrue(CoverStore.reselectImage(for: bookId), "re-selects an existing image")
        XCTAssertNotNil(CoverStore.imageURL(for: bookId), "image still active after reselect")
        XCTAssertNil(CoverStore.override(for: bookId), "no palette should be active")
    }
}
