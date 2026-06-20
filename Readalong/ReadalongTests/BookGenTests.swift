import XCTest
@testable import Readalong

/// Tests for the Phase-B book-generation building blocks that are pure / unit-testable without the
/// network: the chunk splitter (port of chunking.py), chapter detection/splitting, the WAV
/// duration+concatenation math (the "don't trust the header" path), timing assembly, the
/// PDF text-coverage heuristic, and the v1 package writer (round-tripped through the same decode
/// the Library uses). The DashScope synthesis itself can't run here (no key, real cost); it's
/// covered by construction against the proven Python client.
final class BookGenTests: XCTestCase {

    // MARK: - Chapter detection + splitting (mirrors chunking.py _split_by_chapter)

    func testDetectsChapterHeadings() {
        let text = "Intro text.\n\nChapter 1\nThe first part.\n\nChapter 2\nThe second part."
        XCTAssertTrue(BookChunking.detectsChapters(in: text))
        XCTAssertEqual(BookChunking.chapterHeadingCount(in: text), 2)
        XCTAssertFalse(BookChunking.detectsChapters(in: "Just a flat paragraph with no headings."))
    }

    func testSplitOnHeadingsCarvesChaptersAndFrontMatter() {
        let text = "A prologue paragraph.\n\nChapter 1\nFirst body.\n\nChapter 2\nSecond body."
        let parts = BookChunking.splitIntoChapters(text, mode: .headings, wholeTitle: "My Book")
        // Front Matter + 2 chapters.
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0].title, "Front Matter")
        XCTAssertTrue(parts[0].text.contains("prologue"))
        XCTAssertEqual(parts[1].title, "Chapter 1")
        XCTAssertTrue(parts[1].text.contains("First body"))
        XCTAssertEqual(parts[2].title, "Chapter 2")
    }

    func testWholeModeIsOneChapterTitledByBook() {
        let parts = BookChunking.splitIntoChapters("Chapter 1\nText.\n\nChapter 2\nMore.",
                                                   mode: .whole, wholeTitle: "Whole Book")
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts[0].title, "Whole Book")
    }

    func testHeadingsModeWithNoHeadingsFallsBackToWhole() {
        let parts = BookChunking.splitIntoChapters("No headings here.\n\nJust paragraphs.",
                                                   mode: .headings, wholeTitle: "Book")
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts[0].title, "Book")
    }

    func testEmptyTextSplitsToNothing() {
        XCTAssertTrue(BookChunking.splitIntoChapters("   \n\n  ", mode: .whole, wholeTitle: "X").isEmpty)
    }

    // MARK: - Paragraph + sentence chunking (mirrors _paragraph_chunks / _sentence_chunks)

    func testParagraphsPackUnderCap() {
        let p1 = String(repeating: "a", count: 100)
        let p2 = String(repeating: "b", count: 100)
        let p3 = String(repeating: "c", count: 100)
        let text = "\(p1)\n\n\(p2)\n\n\(p3)"
        // Cap 250 packs p1+p2 (202 incl. join) into one chunk, p3 into the next.
        let chunks = BookChunking.paragraphChunks(text, maxChars: 250)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertTrue(chunks[0].contains(p1) && chunks[0].contains(p2))
        XCTAssertTrue(chunks[1].contains(p3))
        // Every chunk respects the cap.
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 250 })
    }

    func testOverLongParagraphFallsBackToSentences() {
        // One paragraph > cap, made of sentences → sentence-split.
        let para = "One sentence here. Two sentence here. Three sentence here. Four sentence here."
        let chunks = BookChunking.paragraphChunks(para, maxChars: 40)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty })
    }

    func testChunkingNeverReturnsEmptyForNonEmptyText() {
        XCTAssertEqual(BookChunking.paragraphChunks("Tiny.", maxChars: 4500), ["Tiny."])
        XCTAssertTrue(BookChunking.paragraphChunks("   ", maxChars: 4500).isEmpty)
    }

    func testCollapseWhitespace() {
        XCTAssertEqual(BookChunking.collapseWhitespace("a  \n b\t c "), "a b c")
    }

    // MARK: - WAV parse / real duration (NEVER trust the header)

    /// Build a WAV whose *declared* data size is wrong but whose real payload is `frames` samples,
    /// to prove duration comes from the actual bytes, not the header field.
    private func makeWAV(frames: Int, sampleRate: UInt32 = 24_000, lyingHeaderSize: UInt32? = nil) -> Data {
        let channels: UInt16 = 1, bits: UInt16 = 16
        let blockAlign = Int(channels) * Int(bits) / 8
        let pcm = Data(count: frames * blockAlign)           // silence, real length
        let declaredData = lyingHeaderSize ?? UInt32(pcm.count)
        let byteRate = sampleRate * UInt32(channels) * UInt32(bits / 8)
        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: Array(s.utf8)) }
        func le32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        ascii("RIFF"); le32(36 + declaredData); ascii("WAVE")
        ascii("fmt "); le32(16); le16(1); le16(channels); le32(sampleRate); le32(byteRate)
        le16(UInt16(blockAlign)); le16(bits)
        ascii("data"); le32(declaredData)
        d.append(pcm)
        return d
    }

    func testRealDurationFromSamplesNotHeader() {
        // 24000 frames @ 24kHz = exactly 1.0s, even though the header lies (claims a huge size).
        let wav = makeWAV(frames: 24_000, lyingHeaderSize: 999_999)
        XCTAssertEqual(WAVTool.realDurationSeconds(wav), 1.0, accuracy: 1e-6)
        let pcm = try? WAVTool.parse(wav)
        XCTAssertEqual(pcm?.frameCount, 24_000)               // clamped to real bytes present
        XCTAssertEqual(pcm?.sampleRate, 24_000)
    }

    func testConcatenateSumsRealDurationsAndWritesValidHeader() throws {
        let a = makeWAV(frames: 12_000)   // 0.5s
        let b = makeWAV(frames: 24_000)   // 1.0s
        let c = makeWAV(frames: 6_000)    // 0.25s
        let out = try WAVTool.concatenate([a, b, c])
        XCTAssertEqual(out.durations, [0.5, 1.0, 0.25])
        XCTAssertEqual(out.totalDuration, 1.75, accuracy: 1e-6)
        // The combined file re-parses with a CORRECT header (total frames = 42000).
        let reparsed = try WAVTool.parse(out.wav)
        XCTAssertEqual(reparsed.frameCount, 42_000)
        XCTAssertEqual(reparsed.durationSeconds, 1.75, accuracy: 1e-6)
    }

    func testConcatenateRejectsFormatMismatch() {
        let a = makeWAV(frames: 1000, sampleRate: 24_000)
        let b = makeWAV(frames: 1000, sampleRate: 16_000)   // different rate
        XCTAssertThrowsError(try WAVTool.concatenate([a, b]))
    }

    func testParseRejectsNonRIFF() {
        XCTAssertThrowsError(try WAVTool.parse(Data("not a wav".utf8)))
    }

    // MARK: - Timing assembly (cumulative chapter-relative segments)

    func testBuildSegmentsCumulativeFromRealDurations() {
        let chunks = ["First paragraph.", "Second paragraph.", "Third."]
        let durs = [2.0, 3.0, 1.5]
        let segs = BookGenerator.buildSegments(chunks: chunks, durations: durs)
        XCTAssertEqual(segs.count, 3)
        XCTAssertEqual(segs[0].start, 0.0, accuracy: 1e-9)
        XCTAssertEqual(segs[0].end, 2.0, accuracy: 1e-9)
        XCTAssertEqual(segs[1].start, 2.0, accuracy: 1e-9)
        XCTAssertEqual(segs[1].end, 5.0, accuracy: 1e-9)
        XCTAssertEqual(segs[2].start, 5.0, accuracy: 1e-9)
        XCTAssertEqual(segs[2].end, 6.5, accuracy: 1e-9)
        XCTAssertEqual(segs[1].text, "Second paragraph.")
    }

    // MARK: - PDF text-coverage heuristic (pure function, no PDFKit)

    func testCoverageOKForDenseText() {
        let dense = String(repeating: "Real readable sentence text here. ", count: 50) // ~1700 chars
        XCTAssertEqual(BookSource.coverage(forText: dense, pageCount: 5), .ok)
    }

    func testCoverageLowDensityForScannedPDF() {
        // 10 pages, ~30 chars/page total → below the 100/page threshold → low density.
        let sparse = String(repeating: "x", count: 300)
        let cov = BookSource.coverage(forText: sparse, pageCount: 10)
        if case let .lowDensity(cpp, pages) = cov {
            XCTAssertEqual(pages, 10)
            XCTAssertLessThan(cpp, BookSource.minCharsPerPage)
        } else {
            XCTFail("expected lowDensity, got \(cov)")
        }
        XCTAssertNotNil(cov.warning)
    }

    func testCoverageEmptyForGarbledExtraction() {
        XCTAssertEqual(BookSource.coverage(forText: "", pageCount: 3), .empty)
        XCTAssertEqual(BookSource.coverage(forText: "   \n  ", pageCount: 5), .empty)
        // A handful of stray glyphs (typical scanned-PDF noise) reads as empty/garbled.
        XCTAssertEqual(BookSource.coverage(forText: "•· — ", pageCount: 8), .empty)
    }

    func testTinyPdfNotFlaggedAsLowDensity() {
        // A 1-page doc with little text isn't flagged (below the min-pages-for-density gate).
        let cov = BookSource.coverage(forText: "A short poster of text, enough letters here.", pageCount: 1)
        XCTAssertEqual(cov, .ok)
    }

    func testNormalizeCollapsesBlankLinesAndLeavesHyphensForTheLLM() {
        // Normalize is whitespace/line-ending tidy ONLY. Word-level repair (de-hyphenation) is the
        // cleaning LLM's job now — so a line-break hyphen is left INTACT here for the model to judge
        // (it knows "exam-\nple" is a broken word but "well-\nknown" is a real compound; a regex can't).
        let raw = "exam-\nple word\r\n\r\n\r\n\r\nnext"
        let n = BookSource.normalize(raw)
        XCTAssertFalse(n.contains("\n\n\n"))                 // 3+ blank lines collapsed to one break
        XCTAssertFalse(n.contains("example"), "normalize must NOT auto-join hyphens — the LLM does that")
        XCTAssertTrue(n.contains("exam-"))                   // hyphen preserved for the cleaner
        XCTAssertTrue(n.contains("next"))
    }

    func testParsePlainTextData() throws {
        let p = BookSource.parsePlainText(Data("Chapter 1\n\nThe valley was wide and the river ran through it slowly.".utf8))
        XCTAssertEqual(p.coverage, .ok)
        XCTAssertNil(p.pageCount)
        XCTAssertTrue(p.text.contains("valley"))
    }

    // MARK: - Package writer (round-tripped through the Library's own decode)

    func testWritePackageRoundTripsAsImportableV1() throws {
        let pid = UUID().uuidString
        let title = "Generated Test Book"
        // Two chapters: one generated (with a real concatenated WAV + segments), one not yet.
        let wav = makeWAV(frames: 24_000)   // 1.0s
        let ch0 = BookPackageWriter.PreparedChapter(
            title: "Chapter 1", wav: wav,
            segments: [.init(start: 0, end: 0.6, text: "Hello there."),
                       .init(start: 0.6, end: 1.0, text: "A second line.")],
            duration: 1.0)
        let ch1 = BookPackageWriter.PreparedChapter(title: "Chapter 2", wav: nil, segments: [], duration: 0)

        let folder = try BookPackageWriter.write(
            projectId: pid, title: title, author: "Tester",
            model: "Qwen3-TTS Flash (cloud)", voice: "Warm narrator", chapters: [ch0, ch1])
        defer { try? FileManager.default.removeItem(at: folder) }

        // The manifest is exactly what ImportedBooks/ReadalongPackage decode.
        let manifestURL = folder.appendingPathComponent("readalong.json")
        let data = try Data(contentsOf: manifestURL)
        let pkg = try JSONDecoder().decode(ReadalongPackage.self, from: data)
        XCTAssertEqual(pkg.title, title)
        XCTAssertEqual(pkg.schema, "readalong/1")
        XCTAssertFalse(pkg.isV2)
        XCTAssertEqual(pkg.chapters.count, 2)
        // Generated chapter references ch0.wav + its human-readable read-along sync file
        // (<BookSlug>_<ChapterSlug>_readalong.json); ungenerated one references neither.
        let syncName = "generated-test-book_chapter-1_readalong.json"
        XCTAssertEqual(pkg.chapters[0].audio, "ch0.wav")
        XCTAssertEqual(pkg.chapters[0].sync, syncName)
        XCTAssertNil(pkg.chapters[1].audio)
        XCTAssertNil(pkg.chapters[1].sync)
        // Files exist on disk.
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("ch0.wav").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(syncName).path))

        // The sync file decodes via SyncLoader with the two timed segments.
        let (segs, dur) = SyncLoader.fromURL(folder.appendingPathComponent(syncName))
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].text, "Hello there.")
        XCTAssertEqual(dur, 1.0, accuracy: 1e-3)
    }

    func testWritePackageLandsInImportedBooksLocation() throws {
        // The package folder is under ImportedBooks.booksDir, so loadAll() picks it up and the
        // library book id matches loadAll's "import-<folder>" convention.
        let pid = UUID().uuidString
        let title = "Lib Visible Book"
        let wav = makeWAV(frames: 6_000)
        let ch = BookPackageWriter.PreparedChapter(
            title: "Chapter 1", wav: wav,
            segments: [.init(start: 0, end: 0.25, text: "Only line.")], duration: 0.25)
        let folder = try BookPackageWriter.write(
            projectId: pid, title: title, author: "Tester",
            model: "M", voice: "V", chapters: [ch])
        defer { try? FileManager.default.removeItem(at: folder) }

        XCTAssertEqual(folder.deletingLastPathComponent().standardizedFileURL,
                       ImportedBooks.booksDir.standardizedFileURL)
        let expectedId = BookPackageWriter.libraryBookId(projectId: pid, title: title)
        XCTAssertEqual(expectedId, "import-" + folder.lastPathComponent)

        // loadAll() builds a Book from it with timed segments (proves it's a valid importable pkg).
        let books = ImportedBooks.loadAll()
        let book = books.first { $0.id == expectedId }
        XCTAssertNotNil(book, "generated package should appear via ImportedBooks.loadAll()")
        XCTAssertEqual(book?.title, title)
        XCTAssertEqual(book?.chapters.first?.segments.count, 1)
    }

    func testRegenerateReplacesOnlyThatChapter() throws {
        // Stable folder per project: writing again overwrites in place (no duplicate book).
        let pid = UUID().uuidString
        let title = "Regen Book"
        let first = try BookPackageWriter.write(
            projectId: pid, title: title, author: "T", model: "M", voice: "V",
            chapters: [
                .init(title: "Chapter 1", wav: makeWAV(frames: 24_000),
                      segments: [.init(start: 0, end: 1, text: "v1 chapter one")], duration: 1.0),
                .init(title: "Chapter 2", wav: nil, segments: [], duration: 0),
            ])
        defer { try? FileManager.default.removeItem(at: first) }

        // Re-generate: chapter 1 preserved (re-passed), chapter 2 now generated.
        let second = try BookPackageWriter.write(
            projectId: pid, title: title, author: "T", model: "M", voice: "V",
            chapters: [
                .init(title: "Chapter 1", wav: makeWAV(frames: 24_000),
                      segments: [.init(start: 0, end: 1, text: "v1 chapter one")], duration: 1.0),
                .init(title: "Chapter 2", wav: makeWAV(frames: 12_000),
                      segments: [.init(start: 0, end: 0.5, text: "now chapter two")], duration: 0.5),
            ])
        XCTAssertEqual(first.standardizedFileURL, second.standardizedFileURL, "same folder reused")
        let pkg = try JSONDecoder().decode(
            ReadalongPackage.self, from: Data(contentsOf: second.appendingPathComponent("readalong.json")))
        XCTAssertEqual(pkg.chapters[0].audio, "ch0.wav")
        XCTAssertEqual(pkg.chapters[1].audio, "ch1.wav")   // now present
    }

    func testSlugIsFilesystemFriendly() {
        XCTAssertEqual(BookPackageWriter.slug("A Tale: of Two—Cities!"), "a-tale-of-two-cities")
        XCTAssertEqual(BookPackageWriter.slug("   "), "book")
    }
}
