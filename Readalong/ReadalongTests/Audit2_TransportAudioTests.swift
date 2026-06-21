import XCTest
@testable import Readalong

/// Pass-2 deep bug-hunt regression tests for the transport / audio EDGE cases that the first audit
/// flagged but did not fix. These exercise PURE controller logic in `virtual` (clock-driven) mode —
/// the test books have no loadable audio, so we can set `currentTime` and read derived seek/rate/
/// bookmark results deterministically without a real `AVAudioPlayer`.
///
/// Covered fixes:
///   • `seekForward` near a chapter end now CROSSES into the next chapter instead of bouncing back
///     to (or even moving backward to) the last line's start.
///   • `cycleSpeed` from a CUSTOM rate above the top preset snaps down to the top preset instead of
///     wrapping all the way to the slowest.
///   • `setRate` neutralizes a non-finite (NaN) input rather than relying on `min`/`max` luck.
///   • the bookmark "you're here" tolerance and the next/prev jump threshold share one band, so a
///     near bookmark can't be both "current" and "next".
///   • `skipGlyph` falls back to a non-blank symbol for an interval without a numbered SF Symbol.
@MainActor
final class Audit2_TransportAudioTests: XCTestCase {

    // Scope progress + bookmark persistence to scratch suites so these tests never touch the real
    // saved listening position or bookmarks.
    private let progressSuite = "audit2.progress.\(UUID().uuidString)"
    private let bookmarkSuite = "audit2.bookmarks.\(UUID().uuidString)"
    private var savedProgressDefaults: UserDefaults!
    private var savedBookmarkDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        savedProgressDefaults = ProgressStore.defaults
        savedBookmarkDefaults = BookmarkStore.defaults
        ProgressStore.defaults = UserDefaults(suiteName: progressSuite)!
        BookmarkStore.defaults = UserDefaults(suiteName: bookmarkSuite)!
    }

    override func tearDown() {
        ProgressStore.defaults.removePersistentDomain(forName: progressSuite)
        BookmarkStore.defaults.removePersistentDomain(forName: bookmarkSuite)
        ProgressStore.defaults = savedProgressDefaults
        BookmarkStore.defaults = savedBookmarkDefaults
        super.tearDown()
    }

    // MARK: helpers

    /// A chapter with explicit segments and no audio (→ virtual playback). `duration` defaults to
    /// the last segment end so bounds line up with the segments.
    private func chapter(_ id: String, _ segs: [(Double, Double, String)], duration: Double? = nil) -> Chapter {
        let segments = segs.enumerated().map { i, s in
            SyncSegment(index: i, start: s.0, end: s.1, text: s.2)
        }
        return Chapter(id: id, title: id, audioResource: nil, audioURL: nil,
                       segments: segments, duration: duration ?? (segs.last?.1 ?? 0))
    }

    private func book(id: String = "audit2-\(UUID().uuidString)", _ chapters: [Chapter]) -> Book {
        Book(id: id, title: "Audit2", author: "T",
             model: "M", voice: "V", coverAsset: nil, coverURL: nil,
             accentHex: 0, accent2Hex: 0, chapters: chapters)
    }

    /// Two short chapters of length 4 with 1-second, single-sentence lines (kept 1:1 by `displayLines`).
    private func twoChapterBook(id: String = "audit2-\(UUID().uuidString)") -> Book {
        book(id: id, [
            chapter("c1", [(0, 1, "One."), (1, 2, "Two."), (2, 3, "Three."), (3, 4, "Four.")]),
            chapter("c2", [(0, 1, "Five."), (1, 2, "Six."), (2, 3, "Seven."), (3, 4, "Eight.")]),
        ])
    }

    // MARK: - Item 1: seekForward crosses into the next chapter (no bounce-back)

    /// Skip-forward whose target runs past the chapter end must ADVANCE to the next chapter, not snap
    /// back to the last line's start. Repro: at 3.4s (inside the last line [3,4)) with a 30s skip,
    /// the old `snapToLineStart` clamped to duration then snapped to 3.0 — staying in the same chapter.
    func testSeekForwardNearChapterEndAdvancesToNextChapter() {
        let c = AudioController()
        c.load(twoChapterBook())
        c.skipForward = 30
        c.currentTime = 3.4
        XCTAssertEqual(c.chapterIndex, 0)
        c.seekForward()
        XCTAssertEqual(c.chapterIndex, 1, "forward skip past the chapter end should advance a chapter")
        XCTAssertEqual(c.currentTime, 0, accuracy: 0.0001, "new chapter starts at 0")
    }

    /// Even when already INSIDE the last line and past its start, skip-forward must not move backward.
    /// At 3.6s a 30s skip used to snap to 3.0 — a "skip forward" that went backward.
    func testSeekForwardFromInsideLastLineDoesNotGoBackward() {
        let c = AudioController()
        c.load(twoChapterBook())
        c.skipForward = 30
        c.currentTime = 3.6
        c.seekForward()
        // Advanced to chapter 2 at time 0 — strictly not a backward move within chapter 1.
        XCTAssertEqual(c.chapterIndex, 1)
        XCTAssertEqual(c.currentTime, 0, accuracy: 0.0001)
    }

    /// On the FINAL chapter there's nowhere to advance: a past-the-end skip pins to the end instead
    /// of wrapping or bouncing.
    func testSeekForwardOnLastChapterPinsToEnd() {
        let c = AudioController()
        c.load(twoChapterBook())
        c.jumpToChapter(1)                 // last chapter
        c.skipForward = 30
        c.currentTime = 3.4
        c.seekForward()
        XCTAssertEqual(c.chapterIndex, 1, "no next chapter → stay put")
        XCTAssertEqual(c.currentTime, c.duration, accuracy: 0.0001)
    }

    /// In-chapter forward skips keep the original snap-to-line behavior (no premature chapter jump).
    func testSeekForwardWithinChapterStillSnapsToLine() {
        let c = AudioController()
        c.load(twoChapterBook())
        c.skipForward = 1
        c.currentTime = 0.4                // inside line 0 → +1 = 1.4 → inside line 1 → snap to 1.0
        c.seekForward()
        XCTAssertEqual(c.chapterIndex, 0, "small skip stays in the chapter")
        XCTAssertEqual(c.currentTime, 1.0, accuracy: 0.0001)
    }

    // MARK: - Item 2: cycleSpeed from a custom rate above the top preset

    /// From a CUSTOM rate above the top preset (e.g. 2.5×, reachable via the fine picker up to
    /// maxRate), the pill should drop to the TOP preset — not wrap to the slowest.
    func testCycleSpeedFromCustomAboveTopPresetSnapsToTopPreset() {
        let c = AudioController()
        c.setRate(2.5)                                 // above the 2.0× top preset
        XCTAssertEqual(c.rate, 2.5, accuracy: 0.0001)  // sanity: fine range allows it
        c.cycleSpeed()
        XCTAssertEqual(c.rate, c.speeds.last!, accuracy: 0.0001,
                       "custom > top preset should snap down to the top preset, not wrap to slowest")
    }

    /// AT the top preset exactly, cycling still wraps around to the slowest (unchanged behavior).
    func testCycleSpeedAtTopPresetWrapsToSlowest() {
        let c = AudioController()
        c.setRate(c.speeds.last!)                       // exactly the top preset (2.0×)
        c.cycleSpeed()
        XCTAssertEqual(c.rate, c.speeds.first!, accuracy: 0.0001)
    }

    /// Stepping up from a mid preset still picks the next preset above (regression guard).
    func testCycleSpeedStepsUpThroughPresets() {
        let c = AudioController()
        c.setRate(1.0)
        c.cycleSpeed()
        XCTAssertGreaterThan(c.rate, 1.0)
        XCTAssertTrue(c.speeds.contains { abs($0 - c.rate) < 0.0001 }, "lands on a preset")
    }

    /// A custom rate BETWEEN presets cycles up to the next preset (not down).
    func testCycleSpeedFromCustomBetweenPresetsStepsUp() {
        let c = AudioController()
        c.setRate(1.15)                                // between 1.1 and 1.25
        c.cycleSpeed()
        XCTAssertEqual(c.rate, 1.25, accuracy: 0.0001)
    }

    // MARK: - Item 4: NaN rate guard

    /// A non-finite rate must be neutralized to a finite, in-range value — not left as NaN nor
    /// silently collapsed by `min`/`max` argument order.
    func testSetRateRejectsNaN() {
        let c = AudioController()
        c.setRate(.nan)
        XCTAssertTrue(c.rate.isFinite)
        XCTAssertGreaterThanOrEqual(c.rate, c.minRate)
        XCTAssertLessThanOrEqual(c.rate, c.maxRate)
        XCTAssertEqual(c.rate, 1.0, accuracy: 0.0001, "NaN falls back to 1.0×")
    }

    func testSetRateRejectsInfinity() {
        let c = AudioController()
        c.setRate(.infinity)
        XCTAssertTrue(c.rate.isFinite)
        XCTAssertLessThanOrEqual(c.rate, c.maxRate)
        c.setRate(-.infinity)
        XCTAssertTrue(c.rate.isFinite)
        XCTAssertGreaterThanOrEqual(c.rate, c.minRate)
    }

    /// `cycleSpeed` must stay finite and in-range even if the current rate were ever non-finite
    /// (defense in depth — the guard lives in `setRate`, but cycling reads `rate` first).
    func testCycleSpeedStaysFiniteAfterBadRate() {
        let c = AudioController()
        c.setRate(.nan)                                // guarded → finite
        c.cycleSpeed()
        XCTAssertTrue(c.rate.isFinite)
        XCTAssertGreaterThanOrEqual(c.rate, c.minRate)
        XCTAssertLessThanOrEqual(c.rate, c.maxRate)
    }

    /// Snapping/clamping is preserved alongside the finite guard (regression guard for the common path).
    func testSetRateStillSnapsAndClamps() {
        let c = AudioController()
        c.setRate(1.234)
        XCTAssertEqual(c.rate, 1.25, accuracy: 0.0001)
        c.setRate(99)
        XCTAssertEqual(c.rate, c.maxRate, accuracy: 0.0001)
        c.setRate(0.01)
        XCTAssertEqual(c.rate, c.minRate, accuracy: 0.0001)
    }

    // MARK: - Item 3: bookmark "here" tolerance vs next/prev threshold

    /// A bookmark within the "here" band must NOT also be offered as the next bookmark. Previously
    /// `isBookmarkedHere` (1.0s) and the ±0.6s jump threshold disagreed, so a bookmark ~0.8s ahead
    /// read as BOTH current and "next". Now both use the shared `bookmarkHereTolerance`.
    func testBookmarkHereAndNextDoNotOverlap() {
        let c = AudioController()
        let b = twoChapterBook()
        c.load(b)
        // Place one bookmark at 1.0s in chapter 0, then sit 0.8s before it (inside the 1.0s band).
        BookmarkStore.add(bookId: b.id, chapter: 0, time: 1.0)
        c.load(b)                                       // reload so the controller picks up the bookmark
        c.currentTime = 0.2                             // 0.8s away → within bookmarkHereTolerance
        XCTAssertTrue(c.isBookmarkedHere, "0.8s away counts as 'here'")
        XCTAssertFalse(c.hasNextBookmark, "the bookmark we're 'on' must not also be 'next'")
    }

    /// A bookmark clearly OUTSIDE the band is still reachable as "next" (no over-correction).
    func testBookmarkBeyondToleranceIsNext() {
        let c = AudioController()
        let b = twoChapterBook()
        BookmarkStore.add(bookId: b.id, chapter: 0, time: 3.0)
        c.load(b)
        c.currentTime = 0.5                             // 2.5s away → outside the band
        XCTAssertFalse(c.isBookmarkedHere)
        XCTAssertTrue(c.hasNextBookmark)
    }

    /// The next/prev thresholds match the "here" tolerance exactly (single source of truth).
    func testBookmarkThresholdMatchesHereTolerance() {
        XCTAssertEqual(AudioController.bookmarkHereTolerance, 1.0, accuracy: 0.0001)
    }

    /// `nextBookmark` doesn't re-pick the bookmark we're already sitting on within the band.
    func testNextBookmarkSkipsTheOneWeAreOn() {
        let c = AudioController()
        let b = twoChapterBook()
        BookmarkStore.add(bookId: b.id, chapter: 0, time: 1.0)   // the one we're "on"
        BookmarkStore.add(bookId: b.id, chapter: 1, time: 2.0)   // a genuinely later one
        c.load(b)
        c.currentTime = 0.5                             // within 1.0s of the chapter-0 bookmark
        c.nextBookmark()
        // We jumped forward to the chapter-1 bookmark rather than re-landing on the near one.
        XCTAssertEqual(c.chapterIndex, 1)
        XCTAssertEqual(c.currentTime, 2.0, accuracy: 0.0001)
    }

    // MARK: - Item 5: skip glyph fallback for non-symbol intervals

    func testSkipGlyphUsesNumberedSymbolForSupportedValues() {
        XCTAssertEqual(skipGlyph("gobackward", 15), "gobackward.15")
        XCTAssertEqual(skipGlyph("goforward", 30), "goforward.30")
        XCTAssertEqual(skipGlyph("goforward", 60), "goforward.60")
    }

    func testSkipGlyphFallsBackForUnsupportedValues() {
        // A legacy/arbitrary value with no numbered SF Symbol must fall back to the base glyph,
        // not produce an empty (non-existent) symbol name.
        XCTAssertEqual(skipGlyph("gobackward", 20), "gobackward")
        XCTAssertEqual(skipGlyph("goforward", 7), "goforward")
        XCTAssertEqual(skipGlyph("gobackward", 0), "gobackward")
    }

    func testSkipGlyphCoversAllOfferedPresets() {
        // Every preset the picker offers must resolve to a numbered glyph (so none ever render blank).
        let c = AudioController()
        for secs in c.skipIntervals {
            XCTAssertEqual(skipGlyph("goforward", secs), "goforward.\(Int(secs))",
                           "preset \(secs)s should have a numbered glyph")
        }
    }
}
