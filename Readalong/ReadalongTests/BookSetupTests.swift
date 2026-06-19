import XCTest
@testable import Readalong

/// Tests for the improved book-SETUP pure logic: the hardened chapter-heading detection across many
/// heading styles (counts + titles), the best-effort author/title auto-extraction, and the
/// whole-book generation-time estimator. All pure/value logic — no network, no UI.
final class BookSetupTests: XCTestCase {

    // MARK: - Chapter detection: heading styles (counts + titles)

    func testDetectsArabicAndRomanAndWordChapters() {
        let text = """
        Chapter 1
        First.

        CHAPTER II
        Second.

        Chapter Three
        Third.
        """
        XCTAssertEqual(BookChunking.chapterHeadingCount(in: text), 3)
        XCTAssertEqual(BookChunking.detectedChapterTitles(in: text), ["Chapter 1", "CHAPTER II", "Chapter Three"])
    }

    func testDetectsChapterWithTrailingTitleAndDash() {
        let text = "Chapter 1 — The River\nbody one.\n\nChapter 2: The Hills\nbody two."
        let titles = BookChunking.detectedChapterTitles(in: text)
        XCTAssertEqual(titles.count, 2)
        XCTAssertEqual(titles[0], "Chapter 1 — The River")
        XCTAssertEqual(titles[1], "Chapter 2: The Hills")
    }

    func testDetectsPartAndBookAndSection() {
        let text = "Part One\na.\n\nPart Two\nb.\n\nBook III\nc."
        XCTAssertEqual(BookChunking.chapterHeadingCount(in: text), 3)
    }

    func testDetectsNamedFrontAndBackMatter() {
        let text = """
        Prologue
        Once upon a time.

        Chapter 1
        The start.

        Epilogue
        The end.
        """
        let titles = BookChunking.detectedChapterTitles(in: text)
        XCTAssertEqual(titles, ["Prologue", "Chapter 1", "Epilogue"])
    }

    func testDetectsBareNumberedHeadings() {
        // "1." / "2." alone on a line are common in plain text exports.
        let text = "1.\nThe first.\n\n2.\nThe second.\n\n3.\nThe third."
        XCTAssertEqual(BookChunking.chapterHeadingCount(in: text), 3)
        XCTAssertEqual(BookChunking.detectedChapterTitles(in: text), ["1", "2", "3"])
    }

    func testDetectsAllCapsTitleLines() {
        let text = "THE BEGINNING\nIt started here.\n\nTHE MIDDLE\nIt continued.\n\nTHE END\nIt finished."
        let titles = BookChunking.detectedChapterTitles(in: text)
        XCTAssertEqual(titles.count, 3)
        // All-caps lines are title-cased for display.
        XCTAssertEqual(titles[0], "The Beginning")
    }

    func testAllCapsRomanNumeralStaysUpper() {
        // A labeled heading ("Part" + Roman) preserves its original casing → "PART IV".
        XCTAssertEqual(BookChunking.detectedChapterTitles(in: "PART IV\nbody.").first, "PART IV")
        // An *untyped* all-caps title line is title-cased, with its Roman-numeral token kept upper.
        XCTAssertTrue(BookChunking.isAllCapsTitleLine("THE BATTLE IV"))
        XCTAssertEqual(BookChunking.detectedChapterTitles(in: "THE BATTLE IV\nbody.").first, "The Battle IV")
    }

    func testWordOrdinalChapters() {
        let text = "Chapter One\na.\n\nChapter Twenty-One\nb.\n\nChapter Ninety Nine\nc."
        XCTAssertEqual(BookChunking.chapterHeadingCount(in: text), 3)
    }

    // MARK: - Over-splitting guards (robust WITHOUT grabbing every capitalized line)

    func testDoesNotSplitPlainProse() {
        let prose = """
        It was a bright cold day in April, and the clocks were striking thirteen.
        Winston Smith, his chin nuzzled into his breast in an effort to escape the
        vile wind, slipped quickly through the glass doors.

        The hallway smelt of boiled cabbage and old rag mats.
        """
        XCTAssertFalse(BookChunking.detectsChapters(in: prose))
        XCTAssertEqual(BookChunking.chapterHeadingCount(in: prose), 0)
    }

    func testCapitalizedSentenceIsNotAHeading() {
        // A normal Title-Case sentence (mixed case, long, ends in a period) is not a heading.
        XCTAssertFalse(BookChunking.isAllCapsTitleLine("This Is A Normal Capitalized Sentence."))
        XCTAssertFalse(BookChunking.detectsChapters(in: "The Quick Brown Fox jumped over."))
    }

    func testLoneLowercaseRomanWordIsNotHeading() {
        // "mix", "did", "i" are roman-spellable but lowercase → must NOT be treated as numbers.
        XCTAssertFalse(BookChunking.detectsChapters(in: "did\nsomething happen here today.\n\nmix\nit well."))
    }

    func testChapterWordFalsePositiveProseNotSplit() {
        // "Chapter and verse" prose shouldn't read as a "Chapter <word>" heading (word vocab is fixed).
        XCTAssertFalse(BookChunking.detectsChapters(in: "Chapter and verse were quoted at length."))
    }

    // MARK: - Splitting integrates the new detection

    func testSplitIntoChaptersUsesHardenedDetection() {
        let text = """
        Prologue
        A beginning.

        CHAPTER I
        The first.

        CHAPTER II
        The second.
        """
        let parts = BookChunking.splitIntoChapters(text, mode: .headings, wholeTitle: "My Book")
        // Prologue is itself a detected heading (not "Front Matter"), then the two chapters.
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts.map { $0.title }, ["Prologue", "CHAPTER I", "CHAPTER II"])
        XCTAssertTrue(parts[1].text.contains("The first"))
    }

    func testZeroChaptersFallsBackToWhole() {
        let parts = BookChunking.splitIntoChapters("Just one flat block of prose, no headings at all.",
                                                   mode: .headings, wholeTitle: "Flat")
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts[0].title, "Flat")
    }

    // MARK: - Parts vs Chapters (the East-of-Eden fix): split by the FINER chapter unit

    /// A Parts+Chapters book (Parts I–V each holding Chapters 1,2,3…) must split CHAPTER-by-chapter,
    /// NOT into the few parts — the part becomes a label prefix on each chapter, not a giant block.
    func testPartsWithChaptersSplitByChapterNotPart() {
        let text = """
        Part One

        Chapter 1
        The Trask valley.

        Chapter 2
        The Hamilton ranch.

        Part Two

        Chapter 3
        Adam grows up.

        Chapter 4
        Cathy arrives.

        Chapter 5
        The wedding.
        """
        // The COUNT the UI shows = real chapters (5), not parts (2).
        XCTAssertEqual(BookChunking.chapterHeadingCount(in: text), 5)

        let parts = BookChunking.splitIntoChapters(text, mode: .headings, wholeTitle: "East of Eden")
        XCTAssertEqual(parts.count, 5, "should split into 5 chapters, not 2 parts")
        // Titles carry their enclosing part as context, e.g. "Part One · Chapter 1".
        XCTAssertEqual(parts[0].title, "Part One · Chapter 1")
        XCTAssertEqual(parts[1].title, "Part One · Chapter 2")
        XCTAssertEqual(parts[2].title, "Part Two · Chapter 3")
        XCTAssertEqual(parts[4].title, "Part Two · Chapter 5")
        // The chapter bodies are real per-chapter slices (not one fused part).
        XCTAssertTrue(parts[0].text.contains("Trask valley"))
        XCTAssertFalse(parts[0].text.contains("Hamilton ranch"), "chapter 1 must not swallow chapter 2")
        XCTAssertTrue(parts[2].text.contains("Adam grows up"))
        // The preview titles match the actual split exactly.
        XCTAssertEqual(BookChunking.detectedChapterTitles(in: text), parts.map { $0.title })
    }

    /// A larger, mixed-numeral Parts+Chapters shape (Roman parts, Arabic chapters) — still per-chapter.
    func testRomanPartsArabicChaptersSplitsByChapter() {
        let text = """
        PART I

        Chapter 1
        Alpha.

        Chapter 2
        Bravo.

        PART II

        Chapter 3
        Charlie.
        """
        XCTAssertEqual(BookChunking.chapterHeadingCount(in: text), 3)
        let parts = BookChunking.splitIntoChapters(text, mode: .headings, wholeTitle: "Book")
        XCTAssertEqual(parts.map { $0.title }, ["PART I · Chapter 1", "PART I · Chapter 2", "PART II · Chapter 3"])
    }

    /// Chapters-only (no parts) → split by chapter, titles unprefixed.
    func testChaptersOnlySplitsByChapter() {
        let text = "Chapter 1\nOne.\n\nChapter 2\nTwo.\n\nChapter 3\nThree."
        let parts = BookChunking.splitIntoChapters(text, mode: .headings, wholeTitle: "Book")
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts.map { $0.title }, ["Chapter 1", "Chapter 2", "Chapter 3"])
    }

    /// Parts-only (no chapters at all) → split by part, since that's the only structure present.
    func testPartsOnlySplitsByPart() {
        let text = "Part One\nThe opening movement of the book.\n\nPart Two\nThe closing movement of the book."
        XCTAssertEqual(BookChunking.chapterHeadingCount(in: text), 2)
        let parts = BookChunking.splitIntoChapters(text, mode: .headings, wholeTitle: "Symphony")
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.map { $0.title }, ["Part One", "Part Two"])
        XCTAssertTrue(parts[0].text.contains("opening movement"))
    }

    /// A part introduction (text between "Part One" and its first chapter) is preserved as its own
    /// section rather than dropped — only a bare, content-free part line gets folded into its chapter.
    func testPartIntroTextIsPreserved() {
        let text = """
        Part One

        This part introduces the valley and its people before the story proper begins here.

        Chapter 1
        The story starts.
        """
        let parts = BookChunking.splitIntoChapters(text, mode: .headings, wholeTitle: "Book")
        // Front Matter (the part intro prose) + the one chapter.
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0].title, "Front Matter")
        XCTAssertTrue(parts[0].text.contains("introduces the valley"))
        XCTAssertEqual(parts[1].title, "Part One · Chapter 1")
    }

    // MARK: - guessAuthor

    func testGuessAuthorFromByLine() {
        let text = "The Great Novel\nby Jane Q. Author\n\nChapter 1\nIt began."
        XCTAssertEqual(BookSource.guessAuthor(fromText: text), "Jane Q. Author")
    }

    func testGuessAuthorFromTitleByLineSameLine() {
        let text = "A Tale of Two Cities by Charles Dickens\n\nThe best of times."
        XCTAssertEqual(BookSource.guessAuthor(fromText: text), "Charles Dickens")
    }

    func testGuessAuthorFromAuthorLabel() {
        let text = "Some Title\nAuthor: Ursula K. Le Guin\n\nBody text follows here."
        XCTAssertEqual(BookSource.guessAuthor(fromText: text), "Ursula K. Le Guin")
    }

    func testGuessAuthorFromWrittenBy() {
        let text = "My Memoir\nWritten by Sam Spade\n\nIt all started."
        XCTAssertEqual(BookSource.guessAuthor(fromText: text), "Sam Spade")
    }

    func testGuessAuthorNilWhenAbsent() {
        let text = "Chapter 1\n\nThe valley was wide and the river ran through it slowly and quietly."
        XCTAssertNil(BookSource.guessAuthor(fromText: text))
    }

    func testGuessAuthorRejectsSentenceAfterBy() {
        // "by the time he arrived, it was dark" is a sentence, not a name — must reject.
        let text = "Standing by the time he finally arrived at the old house it was already dark outside."
        XCTAssertNil(BookSource.guessAuthor(fromText: text))
    }

    func testGuessAuthorIgnoresDeepBody() {
        // A "by Someone" far below the front-matter scan window is ignored.
        let filler = Array(repeating: "Filler line of body prose here.", count: 60).joined(separator: "\n")
        let text = "A Title\n\(filler)\nby Hidden Author"
        XCTAssertNil(BookSource.guessAuthor(fromText: text))
    }

    // MARK: - guessTitle

    func testGuessTitleTakesFirstRealLine() {
        let text = "The Silent Sea\nby Anna Reed\n\nChapter 1\nIt was quiet."
        XCTAssertEqual(BookSource.guessTitle(fromText: text), "The Silent Sea")
    }

    func testGuessTitleSkipsGenericFrontMatter() {
        let text = "Table of Contents\nThe Real Title\nby Someone Here"
        XCTAssertEqual(BookSource.guessTitle(fromText: text), "The Real Title")
    }

    func testGuessTitleSkipsByLine() {
        let text = "by Only An Author\n\nActual Title Line\nMore body."
        // The first line is a "by" line (not a title); the title is the next real line.
        XCTAssertEqual(BookSource.guessTitle(fromText: text), "Actual Title Line")
    }

    func testGuessTitleNilForProseParagraph() {
        let text = "It was the best of times, it was the worst of times, it was the age of wisdom and folly."
        XCTAssertNil(BookSource.guessTitle(fromText: text))
    }

    func testGuessTitleSkipsPublisherBoilerplate() {
        // Penguin-style front matter: the imprint line is skipped; the real title is taken.
        let text = "PENGUIN BOOKS\nEast of Eden\nJohn Steinbeck\n\nThe Salinas Valley is in Northern California."
        XCTAssertEqual(BookSource.guessTitle(fromText: text), "East of Eden")
    }

    func testGuessTitleSkipsPressLine() {
        let text = "Viking Press\nGrapes of Wrath\n\nTo the red country and part of the gray country of Oklahoma."
        XCTAssertEqual(BookSource.guessTitle(fromText: text), "Grapes of Wrath")
    }

    // MARK: - titleFromFileName (the dependable title fallback)

    func testFilenameTitleStripsExtensionAndSeparators() {
        XCTAssertEqual(BookSource.titleFromFileName("East of Eden.pdf"), "East of Eden")
        XCTAssertEqual(BookSource.titleFromFileName("the_great_gatsby.txt"), "The Great Gatsby")
        XCTAssertEqual(BookSource.titleFromFileName("grapes-of-wrath.pdf"), "Grapes of Wrath")
    }

    func testFilenameTitleTitleCasesUniformCasing() {
        // All-lower and all-upper names are prettified, with small joining words kept lowercase.
        XCTAssertEqual(BookSource.titleFromFileName("a tale of two cities.pdf"), "A Tale of Two Cities")
        XCTAssertEqual(BookSource.titleFromFileName("EAST OF EDEN.PDF"), "East of Eden")
    }

    func testFilenameTitlePreservesMixedCase() {
        // A deliberately mixed-case name is left as-is (don't flatten "iRobot" intent).
        XCTAssertEqual(BookSource.titleFromFileName("iRobot.epub"), "iRobot")
    }

    func testFilenameTitleDropsLeadingIndexNumber() {
        XCTAssertEqual(BookSource.titleFromFileName("01 East of Eden.pdf"), "East of Eden")
        XCTAssertEqual(BookSource.titleFromFileName("1. The Sun Also Rises.txt"), "The Sun Also Rises")
        // …but a purely numeric title is kept (no trailing text to promote).
        XCTAssertEqual(BookSource.titleFromFileName("1984.pdf"), "1984")
    }

    func testFilenameTitleNilForEmpty() {
        XCTAssertNil(BookSource.titleFromFileName(".pdf"))
        XCTAssertNil(BookSource.titleFromFileName("   "))
    }

    func testFilenameTitleStripsLeadingPath() {
        // A path-y name (some uploaders send a relative path) keeps only the last component.
        XCTAssertEqual(BookSource.titleFromFileName("books/steinbeck/east of eden.pdf"), "East of Eden")
    }

    // MARK: - Time estimate

    func testTimeEstimateScalesWithChunks() {
        let one = BookTimeEstimator.estimate(chunkCount: 1, chapterCount: 1)
        let many = BookTimeEstimator.estimate(chunkCount: 100, chapterCount: 1)
        XCTAssertGreaterThan(many.lowSeconds, one.lowSeconds)
        XCTAssertGreaterThanOrEqual(many.highSeconds, many.lowSeconds)
        XCTAssertEqual(many.chunkCount, 100)
    }

    func testTimeEstimateZeroForNoChunks() {
        let e = BookTimeEstimator.estimate(chunkCount: 0)
        XCTAssertEqual(e.lowSeconds, 0)
        XCTAssertEqual(e.highSeconds, 0)
        XCTAssertEqual(BookTimeEstimator.friendlyString(e), "—")
    }

    func testTimeEstimateClampsNegative() {
        let e = BookTimeEstimator.estimate(chunkCount: -5, chapterCount: -2)
        XCTAssertEqual(e.chunkCount, 0)
        XCTAssertEqual(e.highSeconds, 0)
    }

    func testFriendlyStringSecondsRange() {
        // A handful of chunks lands under a minute and quotes a "sec" range.
        let e = BookTimeEstimator.estimate(chunkCount: 5, chapterCount: 1)
        let s = BookTimeEstimator.friendlyString(e)
        XCTAssertTrue(s.hasPrefix("≈ "))
        XCTAssertTrue(s.contains("sec"), "expected a seconds estimate, got \(s)")
    }

    func testFriendlyStringMinutesRange() {
        // ~200 chunks is several minutes → a "min" range.
        let e = BookTimeEstimator.estimate(chunkCount: 200, chapterCount: 10)
        let s = BookTimeEstimator.friendlyString(e)
        XCTAssertTrue(s.contains("min"), "expected a minutes estimate, got \(s)")
    }

    func testFriendlyStringHours() {
        // A very large book crosses an hour and reads "hr".
        let e = BookTimeEstimator.estimate(chunkCount: 3000, chapterCount: 50)
        let s = BookTimeEstimator.friendlyString(e)
        XCTAssertTrue(s.contains("hr"), "expected an hours estimate, got \(s)")
    }

    func testApproxChunkCountFromChars() {
        XCTAssertEqual(BookTimeEstimator.approxChunkCount(forChars: 0), 0)
        XCTAssertEqual(BookTimeEstimator.approxChunkCount(forChars: 1), 1)
        // ~ chars / approxCharsPerChunk, rounded up.
        let expected = Int((Double(12_000) / Double(BookTimeEstimator.approxCharsPerChunk)).rounded(.up))
        XCTAssertEqual(BookTimeEstimator.approxChunkCount(forChars: 12_000), expected)
    }

    func testTimeEstimateFromChapterTextsMatchesChunking() {
        // Two short chapters → 2 chunks (one paragraph each) → non-zero, finite estimate.
        let e = BookTimeEstimator.estimate(forChapterTexts: ["A short chapter body.", "Another short body."])
        XCTAssertEqual(e.chunkCount, 2)
        XCTAssertGreaterThan(e.highSeconds, 0)
    }
}
