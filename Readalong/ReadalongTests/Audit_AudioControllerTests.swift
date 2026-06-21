import XCTest
@testable import Readalong

/// Bug-hunt regression tests for `AudioController` timing / seeking / display-line math, plus the
/// two correctness fixes from the audit:
///   • `seek(to:)` must not freeze playback when it cancels an in-progress chapter-intro hold,
///   • the display-line splitter must stay contiguous and in-window so the highlight never drifts.
///
/// These drive PURE logic. We build a book whose chapters have NO loadable audio file, so the
/// controller runs in its `virtual` (clock-driven) mode — that lets us set `currentTime` and read
/// the derived `activeIndex` / seek results deterministically without real `AVAudioPlayer` output.
@MainActor
final class Audit_AudioControllerTests: XCTestCase {

    // Scope progress persistence to a scratch suite so seek/pause/load checkpoints in these tests
    // never overwrite the real saved listening position.
    private let suiteName = "audit.audioctl.\(UUID().uuidString)"
    private var savedDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        savedDefaults = ProgressStore.defaults
        ProgressStore.defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        ProgressStore.defaults.removePersistentDomain(forName: suiteName)
        ProgressStore.defaults = savedDefaults
        super.tearDown()
    }

    // MARK: helpers

    /// A chapter with explicit segments and no audio (→ virtual playback). `duration` defaults to
    /// the last segment end so the controller's bounds line up with the segments.
    private func chapter(_ id: String, _ segs: [(Double, Double, String)], duration: Double? = nil) -> Chapter {
        let segments = segs.enumerated().map { i, s in
            SyncSegment(index: i, start: s.0, end: s.1, text: s.2)
        }
        return Chapter(id: id, title: id, audioResource: nil, audioURL: nil,
                       segments: segments, duration: duration ?? (segs.last?.1 ?? 0))
    }

    private func book(_ chapters: [Chapter]) -> Book {
        Book(id: "audit-\(UUID().uuidString)", title: "Audit", author: "T",
             model: "M", voice: "V", coverAsset: nil, coverURL: nil,
             accentHex: 0, accent2Hex: 0, chapters: chapters)
    }

    /// Short single-sentence lines so `displayLines` keeps them 1:1 (no sentence splitting),
    /// which makes the `activeIndex` ↔ time mapping exact.
    private func sampleBook() -> Book {
        book([chapter("c1", [(0, 1, "One."), (1, 2, "Two."), (2, 3, "Three."), (3, 4, "Four.")])])
    }

    // MARK: activeIndex (binary search over real segments + intro offset)

    func testActiveIndexTracksTimeWithIntroOffset() {
        let c = AudioController()
        c.load(sampleBook())
        // lines[0] is the synthetic intro line, so a real segment at real index i shows at i+1.
        c.currentTime = 0.5
        XCTAssertEqual(c.activeIndex, 1)   // segment 0 ("One.") → display 1
        c.currentTime = 1.5
        XCTAssertEqual(c.activeIndex, 2)
        c.currentTime = 3.9
        XCTAssertEqual(c.activeIndex, 4)   // last segment ("Four.") → display 4
    }

    func testActiveIndexClampsAtBoundaries() {
        let c = AudioController()
        c.load(sampleBook())
        c.currentTime = 0                  // exactly first start
        XCTAssertEqual(c.activeIndex, 1)
        c.currentTime = 4                  // == last end → clamps to last segment, not out of range
        XCTAssertEqual(c.activeIndex, 4)
    }

    // MARK: seekBackward / seekForward snap to the containing line's start

    func testSeekBackwardSnapsToLineStart() {
        let c = AudioController()
        c.load(sampleBook())
        c.skipBack = 1
        c.currentTime = 3.4                // inside segment 3 (["3","4"))
        c.seekBackward()                   // 3.4 - 1 = 2.4 → inside segment 2 → snap to its start (2.0)
        XCTAssertEqual(c.currentTime, 2.0, accuracy: 0.0001)
    }

    func testSeekBackwardClampsAtZero() {
        let c = AudioController()
        c.load(sampleBook())
        c.skipBack = 30
        c.currentTime = 1.5
        c.seekBackward()                   // 1.5 - 30 < 0 → clamps to 0 → snaps to first line start
        XCTAssertEqual(c.currentTime, 0.0, accuracy: 0.0001)
    }

    func testSeekForwardSnapsToLineStart() {
        let c = AudioController()
        c.load(sampleBook())
        c.skipForward = 1
        c.currentTime = 0.4                // inside segment 0
        c.seekForward()                    // 0.4 + 1 = 1.4 → inside segment 1 → snap to 1.0
        XCTAssertEqual(c.currentTime, 1.0, accuracy: 0.0001)
    }

    func testSeekNeverExceedsDuration() {
        let c = AudioController()
        c.load(sampleBook())
        c.seek(to: 999)                    // far past the end
        XCTAssertLessThanOrEqual(c.currentTime, c.duration)
        XCTAssertEqual(c.currentTime, c.duration, accuracy: 0.0001)
        c.seek(to: -50)
        XCTAssertEqual(c.currentTime, 0, accuracy: 0.0001)
    }

    // MARK: AUDIT FIX — seek during the intro hold must not freeze the clock

    /// Repro for the audit fix: starting a chapter intro sets `isPlaying = true` while the audio is
    /// parked, then a transport input (`seek`) cancels the intro. The controller must come out of
    /// the seek still "playing" with the intro cleared — not stuck in the intro/parked state.
    func testSeekDuringIntroClearsIntroAndKeepsPlaying() {
        let c = AudioController()
        c.load(sampleBook())
        c.playFromChapterStart()           // enters the intro hold (isPlaying true, introActive true)
        XCTAssertTrue(c.isPlaying)
        c.seek(to: 2.0)                    // a transport input during the intro
        XCTAssertEqual(c.activeIndex, 3)   // moved to segment 2 ("Three.") at display index 3
        XCTAssertTrue(c.isPlaying)         // still logically playing — clock not frozen by a dead intro
        // The intro is no longer holding the highlight at line 0.
        XCTAssertNotEqual(c.activeIndex, 0)
        c.pause()
    }

    // MARK: rate clamping / snapping

    func testSetRateSnapsAndClamps() {
        let c = AudioController()
        c.setRate(1.234)                   // → nearest 0.05 grid (1.25)
        XCTAssertEqual(c.rate, 1.25, accuracy: 0.0001)
        c.setRate(99)                      // above max
        XCTAssertEqual(c.rate, c.maxRate, accuracy: 0.0001)
        c.setRate(0.01)                    // below min
        XCTAssertEqual(c.rate, c.minRate, accuracy: 0.0001)
    }

    func testCycleSpeedAdvancesThroughPresetsAndWraps() {
        let c = AudioController()
        c.setRate(1.0)
        c.cycleSpeed()
        XCTAssertGreaterThan(c.rate, 1.0)              // moved to the next preset up
        c.setRate(c.speeds.last!)                      // top preset
        c.cycleSpeed()
        XCTAssertEqual(c.rate, c.speeds.first!, accuracy: 0.0001)   // wraps to the slowest
    }

    // MARK: progress is always a finite 0…1 fraction (feeds the scrubber UI)

    func testProgressIsBoundedAndFinite() {
        let c = AudioController()
        c.load(sampleBook())
        c.currentTime = 2.0
        XCTAssertEqual(c.progress, 0.5, accuracy: 0.0001)
        c.seek(to: 999)
        XCTAssertLessThanOrEqual(c.progress, 1.0)
        XCTAssertGreaterThanOrEqual(c.progress, 0.0)
        XCTAssertTrue(c.progress.isFinite)
    }

    func testProgressZeroWhenNoDuration() {
        let c = AudioController()
        c.load(book([chapter("empty", [], duration: 0)]))
        XCTAssertEqual(c.progress, 0)      // duration 0 → guarded, no divide-by-zero / NaN
        XCTAssertTrue(c.progress.isFinite)
    }

    // MARK: displayLines splitter — contiguous & in-window (sync-drift guard)

    func testDisplayLinesKeepsShortSegmentsOneToOne() {
        let segs = [SyncSegment(index: 0, start: 0, end: 1, text: "Short."),
                    SyncSegment(index: 1, start: 1, end: 2, text: "Also short.")]
        let out = AudioController.displayLines(segs)
        XCTAssertEqual(out.count, 2)
    }

    func testDisplayLinesSplitsLongParagraphContiguously() {
        // One long multi-sentence paragraph (≥150 chars) gets split into sentences with
        // interpolated timings that must tile [start, end) with no gaps or overlaps.
        let long = "This is the first sentence and it runs along for a good while indeed. "
                 + "Here comes a second sentence that also carries on at some length truly. "
                 + "And finally a third sentence rounds the paragraph out completely here now."
        let seg = SyncSegment(index: 0, start: 10, end: 20, text: long)
        let out = AudioController.displayLines([seg])
        XCTAssertGreaterThan(out.count, 1, "long multi-sentence paragraph should split")
        XCTAssertEqual(out.first!.start, 10, accuracy: 0.0001)   // window start preserved
        XCTAssertEqual(out.last!.end, 20, accuracy: 0.0001)      // window end preserved
        // Contiguity: each sub-segment's start equals the previous one's end.
        for i in 1..<out.count {
            XCTAssertEqual(out[i].start, out[i - 1].end, accuracy: 0.0001,
                           "gap/overlap between split sentences \(i - 1) and \(i)")
        }
        // Re-indexed 0..<n so the reader's ForEach ids stay unique.
        XCTAssertEqual(out.map { $0.index }, Array(0..<out.count))
    }

    func testSplitSentencesNeverReturnsEmpty() {
        XCTAssertEqual(AudioController.splitSentences("   ").isEmpty, false)   // falls back to [input]
        XCTAssertGreaterThanOrEqual(AudioController.splitSentences("One. Two. Three.").count, 1)
    }
}
