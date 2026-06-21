import XCTest
@testable import Readalong

/// Locks in the reader ↔ audio SYNC CONTRACT that `ReaderView` / `FocusModeView` depend on:
///   • `c.lines` has a synthetic intro line prepended at display index 0, with the real (audio)
///     segments following it re-indexed by +1 while keeping their original start/end times. The
///     reader seeks to `c.lines[cursor].start`, so this mapping must hold or "jump to line" drifts.
///   • `activeIndex` (what the reader highlights) maps the chapter-relative `currentTime` to the
///     correct DISPLAY line, accounting for the intro offset.
///   • bookmark ↔ display-line round-tripping (`toggleBookmarkAtLine` / `bookmarkedLineIndices`)
///     resolves to the same line, so the focus-mode hold-to-bookmark boxes the right passage.
///
/// Bookmarks are scoped to a scratch `UserDefaults` suite so these never touch real progress.
@MainActor
final class Audit_ReaderSyncTests: XCTestCase {

    private let suiteName = "audit.readersync.\(UUID().uuidString)"
    private var savedDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        savedDefaults = BookmarkStore.defaults
        BookmarkStore.defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        BookmarkStore.defaults.removePersistentDomain(forName: suiteName)
        BookmarkStore.defaults = savedDefaults
        super.tearDown()
    }

    // MARK: helpers (virtual book — no audio file)

    private func chapter(_ id: String, _ segs: [(Double, Double, String)]) -> Chapter {
        let segments = segs.enumerated().map { i, s in
            SyncSegment(index: i, start: s.0, end: s.1, text: s.2)
        }
        return Chapter(id: id, title: id, audioResource: nil, audioURL: nil,
                       segments: segments, duration: segs.last?.1 ?? 0)
    }

    private func loadedController() -> AudioController {
        let c = AudioController()
        let b = Book(id: "rs-\(UUID().uuidString)", title: "Sync", author: "T",
                     model: "M", voice: "V", coverAsset: nil, coverURL: nil,
                     accentHex: 0, accent2Hex: 0,
                     chapters: [chapter("c1", [(0, 1, "Alpha."), (1, 2, "Bravo."), (2, 3, "Charlie.")])])
        c.load(b)
        return c
    }

    // MARK: intro-line structure

    func testLinesPrependIntroAndPreserveRealTimes() {
        let c = loadedController()
        // intro + 3 real lines.
        XCTAssertEqual(c.lines.count, 4)
        // Intro line occupies [0, introDuration) at display index 0.
        XCTAssertEqual(c.lines[0].index, 0)
        XCTAssertEqual(c.lines[0].start, 0, accuracy: 0.0001)
        // Real segment 0 ("Alpha.") sits at display index 1 with its ORIGINAL time window.
        XCTAssertEqual(c.lines[1].index, 1)
        XCTAssertEqual(c.lines[1].text, "Alpha.")
        XCTAssertEqual(c.lines[1].start, 0, accuracy: 0.0001)
        XCTAssertEqual(c.lines[1].end, 1, accuracy: 0.0001)
        // Real segment 2 ("Charlie.") → display index 3, window [2,3).
        XCTAssertEqual(c.lines[3].text, "Charlie.")
        XCTAssertEqual(c.lines[3].start, 2, accuracy: 0.0001)
    }

    /// The reader seeks to `c.lines[cursor].start`; verify those targets land in the matching
    /// segment so highlight and audio agree after a "jump to line".
    func testSeekingToLineStartHighlightsThatLine() {
        let c = loadedController()
        // Jump to display line 2 (real "Bravo.", start 1.0).
        let target = c.lines[2].start
        c.seek(to: target)
        XCTAssertEqual(c.activeIndex, 2)
        XCTAssertEqual(c.activeText, "Bravo.")
    }

    // MARK: activeIndex with the intro offset

    func testActiveIndexUsesIntroOffset() {
        let c = loadedController()
        c.currentTime = 0.5
        XCTAssertEqual(c.activeIndex, 1)   // "Alpha." at display 1
        c.currentTime = 2.5
        XCTAssertEqual(c.activeIndex, 3)   // "Charlie." at display 3
    }

    // MARK: bookmark ↔ display-line round-trip

    func testToggleBookmarkAtLineMarksThatDisplayLine() {
        let c = loadedController()
        // Bookmark display line 2 ("Bravo.", real start 1.0).
        c.toggleBookmarkAtLine(2)
        XCTAssertTrue(c.bookmarkedLineIndices.contains(2),
                      "the bookmarked display line should report as marked")
        XCTAssertEqual(c.bookmarkedLineIndices.count, 1)
        // Toggling the same line again removes it.
        c.toggleBookmarkAtLine(2)
        XCTAssertFalse(c.bookmarkedLineIndices.contains(2))
    }

    func testBookmarkAtTimeResolvesToCorrectDisplayLine() {
        let c = loadedController()
        // Add a bookmark directly at t = 2.2 (inside "Charlie.", real index 2 → display index 3).
        BookmarkStore.add(bookId: c.book!.id, chapter: 0, time: 2.2)
        // Force the controller to re-read bookmarks the way an iCloud merge / reload would.
        c.load(c.book!)
        XCTAssertTrue(c.bookmarkedLineIndices.contains(3),
                      "a bookmark inside 'Charlie.' must box display line 3")
    }

    // MARK: bookmark scrubber fractions stay in 0…1

    func testBookmarkFractionsAreBounded() {
        let c = loadedController()
        BookmarkStore.add(bookId: c.book!.id, chapter: 0, time: 2.5)
        c.load(c.book!)
        let fractions = c.bookmarkFractions
        XCTAssertEqual(fractions.count, 1)
        for f in fractions {
            XCTAssertGreaterThanOrEqual(f, 0)
            XCTAssertLessThanOrEqual(f, 1)
            XCTAssertTrue(f.isFinite)
        }
    }
}
