import XCTest
@testable import Readalong

/// Tests for the sleep-timer state machine on `AudioController` — specifically the two modes
/// (minute timer vs. "end of chapter") and the invariants the transport relies on:
///   • the two modes are mutually exclusive (arming one clears the other),
///   • `clearSleep()` turns everything off,
///   • the derived flags (`isSleepArmed`, `sleepIsEndOfChapter`, `sleepRemaining`) reflect state.
///
/// These are the pure state transitions; the actual chapter-boundary pause is exercised by the
/// app at runtime (it needs real audio playback). Driving them here guards against a regression
/// where the modes stop being exclusive or a clear leaves a mode stuck on.
@MainActor
final class AudioControllerSleepTests: XCTestCase {

    func testMinuteTimerArmsAndIsNotEndOfChapter() {
        let c = AudioController()
        c.setSleep(minutes: 15)
        XCTAssertTrue(c.isSleepArmed)
        XCTAssertFalse(c.sleepIsEndOfChapter)
        XCTAssertNotNil(c.sleepRemaining)
        // ~15 minutes out (allow slack for execution time).
        XCTAssertEqual(c.sleepRemaining ?? 0, 15 * 60, accuracy: 5)
    }

    func testEndOfChapterArmsAndHasNoCountdown() {
        let c = AudioController()
        c.setSleepEndOfChapter()
        XCTAssertTrue(c.isSleepArmed)
        XCTAssertTrue(c.sleepIsEndOfChapter)
        XCTAssertNil(c.sleepRemaining)   // chapter-end mode has no minute countdown
    }

    func testModesAreMutuallyExclusive() {
        let c = AudioController()
        // Arm minute timer, then chapter-end: the minute timer must be cleared.
        c.setSleep(minutes: 30)
        c.setSleepEndOfChapter()
        XCTAssertTrue(c.sleepIsEndOfChapter)
        XCTAssertNil(c.sleepRemaining)

        // Arm chapter-end, then a minute timer: chapter-end must be cleared.
        c.setSleepEndOfChapter()
        c.setSleep(minutes: 10)
        XCTAssertFalse(c.sleepIsEndOfChapter)
        XCTAssertNotNil(c.sleepRemaining)
    }

    func testSetSleepNilClearsMinuteTimer() {
        let c = AudioController()
        c.setSleep(minutes: 5)
        c.setSleep(minutes: nil)
        XCTAssertFalse(c.isSleepArmed)
        XCTAssertNil(c.sleepRemaining)
    }

    func testClearSleepClearsBothModes() {
        let c = AudioController()
        c.setSleepEndOfChapter()
        c.clearSleep()
        XCTAssertFalse(c.isSleepArmed)
        XCTAssertFalse(c.sleepIsEndOfChapter)

        c.setSleep(minutes: 20)
        c.clearSleep()
        XCTAssertFalse(c.isSleepArmed)
        XCTAssertNil(c.sleepRemaining)
    }
}
