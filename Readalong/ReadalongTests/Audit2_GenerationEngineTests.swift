import XCTest
@testable import Readalong

/// Audit pass 2 — generation engine. Locks in the concurrency / ordering / math behaviour of
/// `BookGenerator`, `GenerationCoordinator`'s isolation, `BookChunking` boundaries, and the
/// `CostEstimator` / `BookTimeEstimator` math. The network is replaced with a deterministic,
/// in-process `FakeTTSEngine` so the WHOLE pipeline (chunk → WAV → concat → segments → persist)
/// runs without a key or real cost, and cancellation is exercised against a controllable engine.
///
/// All `BookGenerator`/`BookProjectStore` work happens on the main actor (both are `@MainActor`);
/// the project store is pointed at a scratch temp directory and the generated package folder is
/// removed in teardown so nothing leaks between tests.

// MARK: - Fake engine

/// A `TTSEngine` (so it's `@MainActor`, matching the protocol) that returns a real, parseable WAV
/// for each chunk so `WAVTool.concatenate` succeeds. It records every call and can be told to fail
/// the Nth chunk (terminally) or to gate forever so a test can cancel mid-flight.
@MainActor
private final class FakeTTSEngine: TTSEngine {
    private(set) var callCount = 0
    private(set) var receivedTexts: [String] = []
    /// Frames to emit per call (24kHz → frames/24000 seconds). Fixed so durations are predictable.
    var framesPerCall = 24_000
    /// If set, the call whose 0-based index equals this throws a TERMINAL error (fail-fast path).
    var failAtIndex: Int?
    /// When true, every call suspends until cancelled (so a test can cancel a "running" generation).
    var hangForever = false

    func synthesize(text: String, voice: String, model: String?, instructions: String?) async throws -> Data {
        let idx = callCount
        callCount += 1
        receivedTexts.append(text)
        // Throw a TERMINAL DashScope error (not a transient one): the generator's resilient retry fails
        // these fast, so the chapter fails immediately WITHOUT the 4×/2-4-8s backoff. (A generic Error is
        // treated as transient and retried — and `failAtIndex` would then succeed on the retry.)
        if let f = failAtIndex, idx == f { throw DashScopeClient.DashScopeError.missingKey }
        if hangForever {
            // Sleep "forever"; a cancel flips this to a CancellationError, which the generator maps
            // to its .cancelled outcome. The long duration never actually elapses in the test.
            try await Task.sleep(nanoseconds: 60 * 1_000_000_000)
        }
        return Self.makeWAV(frames: framesPerCall)
    }

    /// A minimal but valid 24kHz/16-bit/mono WAV of `frames` silent samples (parseable by `WAVTool`).
    static func makeWAV(frames: Int, sampleRate: UInt32 = 24_000) -> Data {
        let channels: UInt16 = 1, bits: UInt16 = 16
        let blockAlign = Int(channels) * Int(bits) / 8
        let pcm = Data(count: frames * blockAlign)
        let byteRate = sampleRate * UInt32(channels) * UInt32(bits / 8)
        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: Array(s.utf8)) }
        func le32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        ascii("RIFF"); le32(36 + UInt32(pcm.count)); ascii("WAVE")
        ascii("fmt "); le32(16); le16(1); le16(channels); le32(sampleRate); le32(byteRate)
        le16(UInt16(blockAlign)); le16(bits)
        ascii("data"); le32(UInt32(pcm.count))
        d.append(pcm)
        return d
    }
}

// MARK: - Generation engine tests

final class Audit2_GenerationEngineTests: XCTestCase {

    // MARK: scratch project store + package cleanup

    @MainActor
    private func freshProjectStore() -> (BookProjectStore, () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit2gen.\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let prev = BookProjectStore.storageDirectoryOverride
        BookProjectStore.storageDirectoryOverride = dir
        let store = BookProjectStore()
        return (store, {
            BookProjectStore.storageDirectoryOverride = prev
            try? FileManager.default.removeItem(at: dir)
        })
    }

    /// A project whose single chapter splits into exactly `paragraphs` chunks. Each paragraph is sized
    /// to OWN its chunk: longer than half the cap (so two can't pack — `para + "\n\n" + para` > cap) but
    /// under the cap (so it isn't sentence-split). `paragraphChunks` therefore yields one chunk per
    /// paragraph. NOTE: short paragraphs would PACK together into a single chunk (the cap is 4500), which
    /// is why a naive "one short paragraph each" version collapsed to 1 chunk regardless of count.
    private func projectWithChunks(_ paragraphs: Int, title: String = "Audit2 Book") -> BookProject {
        let perParaChars = (BookChunking.defaultMaxChars * 2) / 3   // > cap/2 and < cap → one chunk each
        let paras = (1...paragraphs).map { n in
            "Paragraph \(n). " + String(repeating: "word ", count: perParaChars / 5)
        }
        let chapter = ProjectChapter(title: "Chapter 1", text: paras.joined(separator: "\n\n"))
        return BookProject(title: title, author: "Author", chapters: [chapter])
    }

    // MARK: success path — segments are in chapter order, status flips to done

    @MainActor
    func testGenerateSucceedsAndWritesOrderedSegments() async throws {
        let (store, cleanup) = freshProjectStore(); defer { cleanup() }
        let project = projectWithChunks(5)
        store.add(project)
        let chapterId = project.chapters[0].id
        defer { BookPackageWriter.removePackage(projectId: project.id, title: project.title) }

        // Sanity: the chapter must split into exactly 5 chunks (one per paragraph) for the counts below.
        XCTAssertEqual(
            BookChunking.paragraphChunks(project.chapters[0].text, maxChars: BookGenerator.chunkCharCap).count,
            5, "test setup should yield 5 chunks")

        let engine = FakeTTSEngine()
        engine.framesPerCall = 24_000           // 1.0s per chunk
        let gen = BookGenerator(client: engine)

        await gen.generateChapter(project: project, chapterId: chapterId,
                                  voice: nil, defaultVoiceProviderId: "voice-x", store: store)

        // Terminal state.
        guard case .done = gen.phase else { return XCTFail("expected .done, got \(gen.phase)") }
        XCTAssertEqual(gen.progress, 1, accuracy: 1e-9)
        XCTAssertFalse(gen.isGenerating)
        XCTAssertNil(gen.activeChapterId, "active chapter cleared after finishing")
        XCTAssertEqual(engine.callCount, 5, "one synth per chunk")

        // Store reflects success with the measured duration (5 × 1.0s) and chunk count.
        let ch = store.project(id: project.id)?.chapters[0]
        XCTAssertEqual(ch?.status, .done)
        XCTAssertEqual(ch?.chunkCount, 5)
        XCTAssertEqual(ch?.duration ?? 0, 5.0, accuracy: 1e-3)

        // The persisted sync file must carry strictly increasing, contiguous segment times in order.
        let folder = BookPackageWriter.folderURL(projectId: project.id, title: project.title)
        let syncName = BookPackageWriter.syncFileNames(bookTitle: project.title,
                                                       chapterTitles: ["Chapter 1"])[0]
        let syncData = try Data(contentsOf: folder.appendingPathComponent(syncName))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: syncData) as? [String: Any])
        let rows = try XCTUnwrap(obj["segments"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 5)
        var prevEnd = 0.0
        for row in rows {
            let start = row["start"] as? Double ?? -1
            let end = row["end"] as? Double ?? -1
            XCTAssertEqual(start, prevEnd, accuracy: 1e-3, "segments are contiguous in order")
            XCTAssertGreaterThan(end, start)
            prevEnd = end
        }
        XCTAssertEqual(prevEnd, 5.0, accuracy: 1e-3, "cumulative end equals total duration")
    }

    // MARK: spent cost accumulates across chunks and matches the estimator (with markup)

    @MainActor
    func testSpentCostMatchesEstimatorWithMarkup() async throws {
        let (store, cleanup) = freshProjectStore(); defer { cleanup() }
        let project = projectWithChunks(4)
        store.add(project)
        defer { BookPackageWriter.removePackage(projectId: project.id, title: project.title) }

        let totalChars = project.chapters[0].text.count
        let engine = FakeTTSEngine()
        let gen = BookGenerator(client: engine)
        await gen.generateChapter(project: project, chapterId: project.chapters[0].id,
                                  voice: nil, defaultVoiceProviderId: "voice-x", store: store)

        // After all chunks, spent == estimate(allChunkChars) with markup. Chunks partition the
        // chapter text, so the sum of chunk chars equals the chapter's char count (whitespace-trim
        // can drop a few join chars, so allow a small tolerance via a recomputation from the chunks).
        let chunks = BookChunking.paragraphChunks(project.chapters[0].text,
                                                  maxChars: BookGenerator.chunkCharCap)
        let summedChars = chunks.reduce(0) { $0 + $1.count }
        let expected = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: summedChars, model: nil))
        XCTAssertEqual(gen.spentUSD, expected, accuracy: 1e-9)
        XCTAssertGreaterThan(gen.spentUSD, 0)
        XCTAssertLessThanOrEqual(summedChars, totalChars)
    }

    // MARK: cancellation — mid-flight cancel restores prior status, never marks .failed

    @MainActor
    func testCancelMidGenerationRestoresStatusAndDoesNotFail() async throws {
        let (store, cleanup) = freshProjectStore(); defer { cleanup() }
        let project = projectWithChunks(3)
        store.add(project)
        let chapterId = project.chapters[0].id
        defer { BookPackageWriter.removePackage(projectId: project.id, title: project.title) }

        let engine = FakeTTSEngine()
        engine.hangForever = true                  // every synth gates until cancelled
        let gen = BookGenerator(client: engine)

        // Kick off generation, then cancel it once it's actually running.
        let task = Task { @MainActor in
            await gen.generateChapter(project: project, chapterId: chapterId,
                                      voice: nil, defaultVoiceProviderId: "voice-x", store: store)
        }
        // Spin the main actor until the generator reports it's in flight (cancel handle is set by then).
        for _ in 0..<200 where !gen.isGenerating { await Task.yield() }
        XCTAssertTrue(gen.isGenerating, "generation should be running before we cancel")
        gen.cancel()
        await task.value

        // Cancellation is NOT a failure: phase is .cancelled and the chapter went back to pending
        // (it was pending before), not .failed.
        XCTAssertEqual(gen.phase, .cancelled)
        XCTAssertEqual(store.project(id: project.id)?.chapters[0].status, .pending,
                       "a cancelled chapter is restored to its prior status, never .failed")
        XCTAssertFalse(gen.isGenerating)
    }

    // MARK: cancel handle is in place before the first await (pass-1 item #1 — no lost cancel)

    @MainActor
    func testCancelHandleSetBeforeFirstSuspension() async throws {
        // Because `generateChapter` assigns its cancel handle synchronously on the main actor before
        // it ever suspends, a cancel issued the instant the generator reports `isGenerating` is
        // honoured (the work task sees cancellation and ends as .cancelled rather than running to
        // completion). This guards the "sub-ms window" pass-1 worried about.
        let (store, cleanup) = freshProjectStore(); defer { cleanup() }
        let project = projectWithChunks(2)
        store.add(project)
        defer { BookPackageWriter.removePackage(projectId: project.id, title: project.title) }

        let engine = FakeTTSEngine()
        engine.hangForever = true
        let gen = BookGenerator(client: engine)
        let task = Task { @MainActor in
            await gen.generateChapter(project: project, chapterId: project.chapters[0].id,
                                      voice: nil, defaultVoiceProviderId: "v", store: store)
        }
        for _ in 0..<200 where !gen.isGenerating { await Task.yield() }
        gen.cancel()
        await task.value
        XCTAssertEqual(gen.phase, .cancelled)
        // No partial package should have been written for a cancelled chapter.
        XCTAssertNotEqual(store.project(id: project.id)?.chapters[0].status, .done)
    }

    // MARK: terminal chunk failure → whole chapter fails (retryable), siblings cancelled

    @MainActor
    func testTerminalChunkFailureMarksChapterFailed() async throws {
        let (store, cleanup) = freshProjectStore(); defer { cleanup() }
        let project = projectWithChunks(4)
        store.add(project)
        defer { BookPackageWriter.removePackage(projectId: project.id, title: project.title) }

        let engine = FakeTTSEngine()
        engine.failAtIndex = 0          // the very first chunk throws a terminal error
        let gen = BookGenerator(client: engine)
        await gen.generateChapter(project: project, chapterId: project.chapters[0].id,
                                  voice: nil, defaultVoiceProviderId: "v", store: store)

        guard case .failed = gen.phase else { return XCTFail("expected .failed, got \(gen.phase)") }
        XCTAssertEqual(store.project(id: project.id)?.chapters[0].status, .failed,
                       "a real (non-cancel) failure marks the chapter .failed so it can be retried")
    }

    // MARK: re-entrancy — a second generate while one is running is a no-op

    @MainActor
    func testSecondGenerateWhileBusyIsIgnored() async throws {
        let (store, cleanup) = freshProjectStore(); defer { cleanup() }
        let project = projectWithChunks(2)
        store.add(project)
        defer { BookPackageWriter.removePackage(projectId: project.id, title: project.title) }

        let engine = FakeTTSEngine()
        engine.hangForever = true
        let gen = BookGenerator(client: engine)
        let first = Task { @MainActor in
            await gen.generateChapter(project: project, chapterId: project.chapters[0].id,
                                      voice: nil, defaultVoiceProviderId: "v", store: store)
        }
        for _ in 0..<200 where !gen.isGenerating { await Task.yield() }
        let callsBefore = engine.callCount

        // Second call returns immediately (guard `!isGenerating`) without touching the engine further.
        await gen.generateChapter(project: project, chapterId: project.chapters[0].id,
                                  voice: nil, defaultVoiceProviderId: "v", store: store)
        XCTAssertEqual(engine.callCount, callsBefore, "the busy guard prevents a second generation")

        gen.cancel()
        await first.value
    }

    // MARK: empty chapter text → .failed (.noText), engine never called

    @MainActor
    func testEmptyChapterTextFailsWithoutCallingEngine() async throws {
        let (store, cleanup) = freshProjectStore(); defer { cleanup() }
        var project = BookProject(title: "Empty", author: "A",
                                  chapters: [ProjectChapter(title: "Chapter 1", text: "   \n\n  ")])
        store.add(project)
        project = try XCTUnwrap(store.project(id: project.id))
        defer { BookPackageWriter.removePackage(projectId: project.id, title: project.title) }

        let engine = FakeTTSEngine()
        let gen = BookGenerator(client: engine)
        await gen.generateChapter(project: project, chapterId: project.chapters[0].id,
                                  voice: nil, defaultVoiceProviderId: "v", store: store)

        guard case .failed = gen.phase else { return XCTFail("expected .failed for empty text") }
        XCTAssertEqual(engine.callCount, 0, "no synthesis is attempted when there's nothing to narrate")
    }

    // MARK: regenerating one chapter preserves a previously-generated sibling

    @MainActor
    func testRegeneratePreservesAlreadyGeneratedSibling() async throws {
        let (store, cleanup) = freshProjectStore(); defer { cleanup() }
        let chA = ProjectChapter(title: "Chapter 1", text: "Alpha para one.\n\nAlpha para two.")
        let chB = ProjectChapter(title: "Chapter 2", text: "Bravo para one.\n\nBravo para two.")
        let project = BookProject(title: "Two Chapter Book", author: "A", chapters: [chA, chB])
        store.add(project)
        defer { BookPackageWriter.removePackage(projectId: project.id, title: project.title) }

        let engine = FakeTTSEngine()
        let gen = BookGenerator(client: engine)
        // Generate chapter 1.
        await gen.generateChapter(project: store.project(id: project.id)!, chapterId: chA.id,
                                  voice: nil, defaultVoiceProviderId: "v", store: store)
        guard case .done = gen.phase else { return XCTFail("ch1 should generate") }

        let folder = BookPackageWriter.folderURL(projectId: project.id, title: project.title)
        let ch0WavBefore = try Data(contentsOf: folder.appendingPathComponent("ch0.wav"))

        // Now generate chapter 2; chapter 1's audio must be preserved (read back from disk) and listed.
        let gen2 = BookGenerator(client: engine)
        await gen2.generateChapter(project: store.project(id: project.id)!, chapterId: chB.id,
                                   voice: nil, defaultVoiceProviderId: "v", store: store)
        guard case .done = gen2.phase else { return XCTFail("ch2 should generate") }

        let ch0WavAfter = try Data(contentsOf: folder.appendingPathComponent("ch0.wav"))
        XCTAssertEqual(ch0WavAfter, ch0WavBefore, "chapter 1's audio is preserved across a chapter-2 regen")

        // Both chapters appear as done in the store.
        let chapters = store.project(id: project.id)?.chapters ?? []
        XCTAssertEqual(chapters.filter { $0.status == .done }.count, 2)

        // Manifest lists both chapters with audio refs.
        let manifest = try Data(contentsOf: folder.appendingPathComponent("readalong.json"))
        let pkg = try JSONDecoder().decode(ReadalongPackage.self, from: manifest)
        XCTAssertEqual(pkg.chapters.count, 2)
        XCTAssertTrue(pkg.chapters.allSatisfy { $0.audio != nil && $0.sync != nil })
    }

    // MARK: - GenerationCoordinator isolation / gating

    @MainActor
    func testCoordinatorBusyFlagTracksActiveChapter() {
        let coord = GenerationCoordinator()
        XCTAssertFalse(coord.isBusy)
        XCTAssertFalse(coord.isGenerating(projectId: "p", chapterId: "c"))
        XCTAssertNil(coord.activeChapterId)
        // clearError on a fresh coordinator is a harmless no-op.
        coord.clearError()
        XCTAssertNil(coord.lastError)
        // cancel() when idle is safe.
        coord.cancel()
    }

    // MARK: - buildSegments edge cases (pure)

    func testBuildSegmentsClampsNegativeAndShortDurations() {
        // Fewer durations than chunks → missing ones contribute 0; a negative duration clamps to 0.
        let chunks = ["one", "two", "three"]
        let durs = [2.0, -5.0]      // 3rd missing, 2nd negative
        let segs = BookGenerator.buildSegments(chunks: chunks, durations: durs)
        XCTAssertEqual(segs.count, 3)
        XCTAssertEqual(segs[0].start, 0.0, accuracy: 1e-9)
        XCTAssertEqual(segs[0].end, 2.0, accuracy: 1e-9)
        // Negative clamps to 0 → zero-length segment, offset unchanged.
        XCTAssertEqual(segs[1].start, 2.0, accuracy: 1e-9)
        XCTAssertEqual(segs[1].end, 2.0, accuracy: 1e-9)
        // Missing duration → 0 length, still contiguous.
        XCTAssertEqual(segs[2].start, 2.0, accuracy: 1e-9)
        XCTAssertEqual(segs[2].end, 2.0, accuracy: 1e-9)
    }

    func testBuildSegmentsCollapsesWhitespaceInDisplayText() {
        let segs = BookGenerator.buildSegments(chunks: ["Line one.\n\n  Line two."], durations: [1.0])
        XCTAssertEqual(segs.first?.text, "Line one. Line two.", "segment text is whitespace-collapsed")
    }

    // MARK: - Chunking boundary math

    func testParagraphJoinAccountsForSeparatorLength() {
        // Two 100-char paragraphs join with "\n\n" (2 chars) → 202. Cap 201 must NOT pack them.
        let p = String(repeating: "x", count: 100)
        XCTAssertEqual(BookChunking.paragraphChunks("\(p)\n\n\(p)", maxChars: 201).count, 2)
        XCTAssertEqual(BookChunking.paragraphChunks("\(p)\n\n\(p)", maxChars: 202).count, 1)
    }

    func testSentenceChunkingSplitsOverLongParagraph() {
        // A single paragraph over the cap is split on sentence boundaries.
        let para = "Sentence one is here. Sentence two follows. Sentence three ends it."
        let chunks = BookChunking.sentenceChunks(para, maxChars: 30)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty })
        // Reassembling the sentence chunks recovers all the words (no text dropped).
        let rejoined = chunks.joined(separator: " ")
        for word in ["one", "two", "three"] {
            XCTAssertTrue(rejoined.contains(word), "no sentence content is lost in chunking")
        }
    }

    func testChunkCharCapMatchesChunkingDefault() {
        XCTAssertEqual(BookGenerator.chunkCharCap, BookChunking.defaultMaxChars)
    }

    // MARK: - Cost / time estimator math

    func testEstimateTTSCostScalesLinearlyAndClampsNegative() {
        let one = CostEstimator.estimateTTSCost(numChars: 1_000)
        let two = CostEstimator.estimateTTSCost(numChars: 2_000)
        XCTAssertEqual(two, one * 2, accuracy: 1e-12)
        XCTAssertEqual(CostEstimator.estimateTTSCost(numChars: -100), 0)
    }

    func testWithMarkupNeverDipsBelowCostForNegativePct() {
        XCTAssertEqual(CostEstimator.withMarkup(1.0, pct: 0.20), 1.2, accuracy: 1e-12)
        XCTAssertEqual(CostEstimator.withMarkup(1.0, pct: -0.5), 1.0, accuracy: 1e-12,
                       "a negative markup is treated as no markup, never a discount")
    }

    func testTimeEstimateZeroChunksIsZeroAndFormatsAsDash() {
        let zero = BookTimeEstimator.estimate(chunkCount: 0)
        XCTAssertEqual(zero.lowSeconds, 0)
        XCTAssertEqual(zero.highSeconds, 0)
        XCTAssertEqual(BookTimeEstimator.friendlyString(zero), "—")
    }

    func testTimeEstimateLowNeverExceedsHigh() {
        for chunks in [1, 5, 37, 250] {
            let e = BookTimeEstimator.estimate(chunkCount: chunks, chapterCount: 3)
            XCTAssertLessThanOrEqual(e.lowSeconds, e.highSeconds)
            XCTAssertEqual(e.chunkCount, chunks)
        }
    }

    func testApproxChunkCountClampsAndRoundsUp() {
        XCTAssertEqual(BookTimeEstimator.approxChunkCount(forChars: 0), 0)
        XCTAssertEqual(BookTimeEstimator.approxChunkCount(forChars: -10), 0)
        XCTAssertEqual(BookTimeEstimator.approxChunkCount(forChars: 1), 1, "any text is at least one chunk")
    }
}
