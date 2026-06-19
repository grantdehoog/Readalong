import XCTest
@testable import Readalong

/// Tests for the book-GENERATION flow logic added in the Create-a-Book overhaul: the
/// next-chapter-to-generate selection (task 3), the per-chapter / remaining-book cost figures, the
/// change-narrator-between-chapters bookkeeping (task 4), and the parts of the generation plumbing
/// that are pure / testable without the network.
///
/// The DashScope synthesis itself can't run here (no key, real cost); the `GenerationCoordinator`'s
/// *network* path is covered by construction (see its `// VERIFY ON DEVICE` notes). What's tested
/// here is the state these surfaces drive: which chapter is offered next, what it costs, and that
/// switching narrators only affects the chapters not yet generated and persists across a reload.
final class BookGenFlowTests: XCTestCase {

    // MARK: - Helpers

    /// A scratch on-disk directory for an isolated `BookProjectStore` (the store now persists to a
    /// FILE, not `UserDefaults` — task 1), with a restore closure the caller defers that restores the
    /// previous override and deletes the temp directory.
    @MainActor
    private func freshProjectSuite() -> (URL, () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookgenflow.tests.\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let prev = BookProjectStore.storageDirectoryOverride
        BookProjectStore.storageDirectoryOverride = dir
        return (dir, {
            BookProjectStore.storageDirectoryOverride = prev
            try? FileManager.default.removeItem(at: dir)
        })
    }

    /// A project with `count` chapters, each ~`charsEach` characters, all pending unless overridden.
    private func makeProject(count: Int, charsEach: Int = 1_000,
                             voiceId: String? = nil) -> BookProject {
        let chapters = (1...count).map { i in
            ProjectChapter(title: "Chapter \(i)", text: String(repeating: "a", count: charsEach))
        }
        return BookProject(title: "Test Book", author: "Author", voiceId: voiceId, chapters: chapters)
    }

    // MARK: - Next-chapter selection (task 3)

    func testNextChapterIsFirstPendingInOrder() {
        let p = makeProject(count: 3)
        // Fresh book → Chapter 1 is offered.
        XCTAssertEqual(p.nextChapterToGenerate?.title, "Chapter 1")
        // The two after it are the "later pending" set.
        XCTAssertEqual(p.laterPendingChapters.map(\.title), ["Chapter 2", "Chapter 3"])
        XCTAssertEqual(p.pendingChapters.count, 3)
    }

    func testNextChapterSkipsDoneChaptersButCountsFailedAsPending() {
        var p = makeProject(count: 3)
        p.chapters[0].status = .done       // ch1 generated
        p.chapters[1].status = .failed     // ch2 failed → still "to do" (retry next)
        XCTAssertEqual(p.nextChapterToGenerate?.title, "Chapter 2", "failed chapter is offered next")
        XCTAssertEqual(p.laterPendingChapters.map(\.title), ["Chapter 3"])
        XCTAssertEqual(p.pendingChapters.map(\.title), ["Chapter 2", "Chapter 3"])
    }

    func testNoNextChapterWhenAllDone() {
        var p = makeProject(count: 2)
        p.chapters[0].status = .done
        p.chapters[1].status = .done
        XCTAssertNil(p.nextChapterToGenerate)
        XCTAssertTrue(p.allGenerated)
        XCTAssertTrue(p.laterPendingChapters.isEmpty)
    }

    func testNextChapterAfterGeneratingFirstIsSecond() {
        var p = makeProject(count: 3)
        p.chapters[0].status = .done       // generated only chapter 1 (the default-first flow)
        XCTAssertEqual(p.nextChapterToGenerate?.title, "Chapter 2")
        XCTAssertEqual(p.generatedCount, 1)
        XCTAssertTrue(p.anyGenerated)
        XCTAssertFalse(p.allGenerated)
    }

    // MARK: - Cost figures for the next press + remaining book (tasks 1+3 labels)

    func testNextChapterCostMatchesEstimatorWithMarkup() {
        let p = makeProject(count: 3, charsEach: 2_000)
        guard let next = p.nextChapterToGenerate else { return XCTFail("expected a next chapter") }
        let expected = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: next.chars))
        // 2,000 chars × $0.013/1k × 1.20 markup.
        XCTAssertEqual(expected, 2_000 * (0.013 / 1_000) * 1.20, accuracy: 1e-9)
        XCTAssertEqual(next.chars, 2_000)
    }

    func testRemainingBookCostIsSumOfLaterPendingChapters() {
        var p = makeProject(count: 4, charsEach: 1_500)
        p.chapters[0].status = .done       // ch1 done → next is ch2, "later" = ch3+ch4
        let laterChars = p.laterPendingChapters.reduce(0) { $0 + $1.chars }
        XCTAssertEqual(laterChars, 3_000)  // two chapters × 1,500
        let laterCost = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: laterChars))
        XCTAssertEqual(laterCost, 3_000 * (0.013 / 1_000) * 1.20, accuracy: 1e-9)
    }

    // MARK: - Change narrator between chapters (task 4)

    func testEffectiveVoiceDefaultsToCreationVoiceThenFollowsCurrent() {
        // currentVoiceId defaults to the creation voiceId.
        let p = BookProject(title: "B", author: "A", voiceId: "voice-1",
                            chapters: [ProjectChapter(title: "C1", text: "x")])
        XCTAssertEqual(p.currentVoiceId, "voice-1")
        XCTAssertEqual(p.effectiveVoiceId, "voice-1")

        // Switching the current voice changes effective but leaves the original voiceId.
        var p2 = p
        p2.currentVoiceId = "voice-2"
        XCTAssertEqual(p2.effectiveVoiceId, "voice-2")
        XCTAssertEqual(p2.voiceId, "voice-1", "creation voice is preserved")
    }

    @MainActor
    func testSetCurrentVoicePersistsAndSurvivesReload() {
        let (_, restore) = freshProjectSuite()
        defer { restore() }

        let store = BookProjectStore()
        let project = makeProject(count: 2, voiceId: "voice-A")
        store.add(project)

        // Change the narrator for the upcoming chapters.
        store.setCurrentVoice("voice-B", inProjectId: project.id)
        XCTAssertEqual(store.project(id: project.id)?.currentVoiceId, "voice-B")
        XCTAssertEqual(store.project(id: project.id)?.voiceId, "voice-A", "creation voice unchanged")

        // A brand-new store reading the same suite sees the persisted choice.
        let store2 = BookProjectStore()
        XCTAssertEqual(store2.project(id: project.id)?.currentVoiceId, "voice-B")
        XCTAssertEqual(store2.project(id: project.id)?.effectiveVoiceId, "voice-B")
    }

    @MainActor
    func testGeneratedChapterKeepsItsVoiceWhileNextUsesNewNarrator() {
        let (_, restore) = freshProjectSuite()
        defer { restore() }

        let store = BookProjectStore()
        var project = makeProject(count: 2, voiceId: "voice-A")
        // Simulate chapter 1 having been generated with voice-A (what the generator records).
        project.chapters[0].status = .done
        project.chapters[0].voiceId = "voice-A"
        store.add(project)

        // User switches the narrator for the chapters ahead.
        store.setCurrentVoice("voice-B", inProjectId: project.id)
        let updated = store.project(id: project.id)!

        // Chapter 1 keeps voice-A; the next chapter (2) will use the project's current voice-B.
        XCTAssertEqual(updated.chapters[0].voiceId, "voice-A")
        XCTAssertEqual(updated.nextChapterToGenerate?.title, "Chapter 2")
        XCTAssertEqual(updated.effectiveVoiceId, "voice-B")
    }

    // MARK: - Per-chapter status persistence (the hot path during generation)

    @MainActor
    func testSetChapterStatusPersistsThroughReload() {
        let (_, restore) = freshProjectSuite()
        defer { restore() }

        let store = BookProjectStore()
        let project = makeProject(count: 2)
        store.add(project)

        var ch = store.project(id: project.id)!.chapters[0]
        ch.status = .done
        ch.duration = 12.5
        ch.chunkCount = 3
        ch.voiceId = "voice-X"
        store.setChapter(ch, inProjectId: project.id)

        let reloaded = BookProjectStore().project(id: project.id)!
        XCTAssertEqual(reloaded.chapters[0].status, .done)
        XCTAssertEqual(reloaded.chapters[0].duration, 12.5, accuracy: 1e-9)
        XCTAssertEqual(reloaded.chapters[0].chunkCount, 3)
        XCTAssertEqual(reloaded.chapters[0].voiceId, "voice-X")
        XCTAssertEqual(reloaded.generatedCount, 1)
    }

    // MARK: - Large-text persistence (task 1: file storage, NOT UserDefaults)

    /// A project carrying a ~1.5 MB chapter text round-trips through save → reload via the FILE
    /// without loss. This is the regression test for the P0 crash: the same data written to
    /// `UserDefaults` would exceed tvOS's ~1 MB limit, fail the write, and corrupt the prefs domain
    /// (blank screen on relaunch). The file-backed store has no such limit.
    @MainActor
    func testLargeBookTextRoundTripsThroughFileStore() {
        let (_, restore) = freshProjectSuite()
        defer { restore() }

        // ~1.5 MB of text in a single chapter (well over the ~1 MB UserDefaults cap).
        let bigText = String(repeating: "East of Eden. ", count: 110_000)
        XCTAssertGreaterThan(bigText.utf8.count, 1_400_000, "test text should exceed the UserDefaults limit")

        let store = BookProjectStore()
        let project = BookProject(title: "Big Book", author: "Steinbeck",
                                  chapters: [ProjectChapter(title: "Chapter 1", text: bigText)])
        store.add(project)

        // A brand-new store reading the same directory recovers the full text intact.
        let reloaded = BookProjectStore().project(id: project.id)
        XCTAssertNotNil(reloaded, "the large project survived persistence")
        XCTAssertEqual(reloaded?.chapters.first?.text.count, bigText.count, "no truncation/loss")
        XCTAssertEqual(reloaded?.chapters.first?.text, bigText)
    }

    /// The legacy-recovery path: a pre-existing oversized blob in `UserDefaults` is migrated to the
    /// file on init AND the legacy key is always cleared (so a corrupted prefs domain heals). After
    /// init the projects are readable from the file and the legacy key is gone.
    @MainActor
    func testLegacyUserDefaultsBlobMigratesToFileAndKeyIsCleared() {
        let (_, restore) = freshProjectSuite()
        defer { restore() }

        let legacyKey = "create.bookProjects.v1"
        let d = UserDefaults.standard
        let savedLegacy = d.data(forKey: legacyKey)
        defer { if let savedLegacy { d.set(savedLegacy, forKey: legacyKey) } else { d.removeObject(forKey: legacyKey) } }

        // Seed a legacy blob directly under the old key (as a broken install would have).
        let legacyProject = makeProject(count: 2, voiceId: "voice-legacy")
        d.set(try! JSONEncoder().encode([legacyProject]), forKey: legacyKey)

        // Constructing the store migrates it to the file and removes the legacy key.
        let store = BookProjectStore()
        XCTAssertNotNil(store.project(id: legacyProject.id), "legacy project migrated into the store")
        XCTAssertNil(d.data(forKey: legacyKey), "legacy UserDefaults key cleared (prefs healed)")

        // A second store (file now present) still sees it and never re-reads the (now-empty) key.
        XCTAssertNotNil(BookProjectStore().project(id: legacyProject.id))
    }

    // MARK: - Library book id (the toast's open target, task 5)

    func testLibraryBookIdIsStableForAProject() {
        // The coordinator's completion payload resolves the finished book via this id; it must match
        // what the package writer / Library use, and be stable for a given project+title.
        let pid = "abcdef0123456789"
        let id1 = BookPackageWriter.libraryBookId(projectId: pid, title: "East of Eden")
        let id2 = BookPackageWriter.libraryBookId(projectId: pid, title: "East of Eden")
        XCTAssertEqual(id1, id2)
        XCTAssertTrue(id1.hasPrefix("import-gen-"))
    }
}
