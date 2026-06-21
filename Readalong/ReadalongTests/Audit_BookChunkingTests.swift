import XCTest
@testable import Readalong

/// Audit tests (Agent 2) for `BookChunking` boundary behavior — the text splitter that decides how
/// many TTS calls (and timed segments) a chapter becomes. Off-by-one or empty-chunk mistakes here cost
/// real money (an extra call) and corrupt timing (an empty segment), so these pin the edges the
/// existing `BookGenTests` leaves uncovered: exact cap boundaries, an over-cap single sentence,
/// unicode length, blank/whitespace input, and the paragraph/sentence primitives.
final class Audit_BookChunkingTests: XCTestCase {

    // MARK: - Paragraph chunking boundaries

    func testTwoParagraphsExactlyAtCapPackIntoOne() {
        // 100 + 100 + 2 (join) = 202; cap 202 → one chunk (boundary inclusive).
        let p = String(repeating: "a", count: 100)
        let chunks = BookChunking.paragraphChunks("\(p)\n\n\(p)", maxChars: 202)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].count, 202)
    }

    func testTwoParagraphsOneOverCapSplit() {
        // Same two paragraphs, cap 201 → the join would push to 202 > 201, so they split.
        let p = String(repeating: "a", count: 100)
        let chunks = BookChunking.paragraphChunks("\(p)\n\n\(p)", maxChars: 201)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 201 })
    }

    func testEveryChunkRespectsCapForManyParagraphs() {
        // 20 paragraphs of 300 chars, cap 1000 → packs ~3 per chunk; none may exceed the cap.
        let paras = (0..<20).map { _ in String(repeating: "x", count: 300) }
        let chunks = BookChunking.paragraphChunks(paras.joined(separator: "\n\n"), maxChars: 1000)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 1000 }, "no chunk may exceed the per-call cap")
        // No data lost: every paragraph's content survives in some chunk.
        let joined = chunks.joined(separator: "\n\n")
        XCTAssertEqual(joined.filter { $0 == "x" }.count, 20 * 300)
    }

    func testSingleSentenceLongerThanCapIsEmittedWhole() {
        // A single >cap sentence (no sentence-final punctuation to split on) is never hard-cut mid-word.
        let oneWord = String(repeating: "b", count: 5000)
        let chunks = BookChunking.paragraphChunks(oneWord, maxChars: 4500)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].count, 5000, "an unsplittable over-cap chunk is emitted whole, not truncated")
    }

    func testOverLongParagraphSplitsOnSentencesUnderCap() {
        // A paragraph well over the cap, made of short sentences, splits into multiple under-cap chunks.
        let sentence = "This is a sentence. "
        let para = String(repeating: sentence, count: 50)   // ~1000 chars
        let chunks = BookChunking.paragraphChunks(para, maxChars: 200)
        XCTAssertGreaterThan(chunks.count, 1)
        // Each packed sentence-chunk stays within cap (the sentences are short).
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 200 })
    }

    func testBlankAndWhitespaceInputYieldNoChunks() {
        XCTAssertTrue(BookChunking.paragraphChunks("", maxChars: 4500).isEmpty)
        XCTAssertTrue(BookChunking.paragraphChunks("   \n\n  \t ", maxChars: 4500).isEmpty)
    }

    func testNoEmptyOrUntrimmedChunks() {
        // Leading/trailing whitespace and blank paragraphs must not produce empty or padded chunks.
        let text = "\n\n   First.   \n\n\n\n   Second.   \n\n"
        let chunks = BookChunking.paragraphChunks(text, maxChars: 4500)
        XCTAssertFalse(chunks.contains { $0.isEmpty })
        XCTAssertFalse(chunks.contains { $0 != $0.trimmingCharacters(in: .whitespacesAndNewlines) })
    }

    func testUnicodeCountedByCharacterNotByte() {
        // Emoji/accented characters count as one Character each (Swift String.count) — a chunk of 5
        // multi-byte characters is well under a tiny cap, so it stays one chunk (no byte-based split).
        let chunks = BookChunking.paragraphChunks("é🎧ü🚀ñ", maxChars: 10)
        XCTAssertEqual(chunks, ["é🎧ü🚀ñ"])
    }

    func testZeroOrNegativeCapDoesNotCrashAndStillChunks() {
        // The cap is floored to 1 internally — a 0/negative cap must not divide-by-zero or hang.
        XCTAssertFalse(BookChunking.paragraphChunks("Some text here.", maxChars: 0).isEmpty)
        XCTAssertFalse(BookChunking.paragraphChunks("Some text here.", maxChars: -5).isEmpty)
    }

    // MARK: - Sentence chunking

    func testSentenceChunksPackUnderCap() {
        let text = "One sentence here. Two sentence here. Three sentence here."
        let chunks = BookChunking.sentenceChunks(text, maxChars: 40)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty })
    }

    func testSentenceChunksJoinWithSingleSpace() {
        // Two short sentences under the cap join with exactly one space (matching `_sentence_chunks`).
        let chunks = BookChunking.sentenceChunks("A. B.", maxChars: 4500)
        XCTAssertEqual(chunks, ["A. B."])
    }

    // MARK: - Primitives: splitParagraphs / splitSentences

    func testSplitParagraphsHandlesMixedLineEndingsAndBlankRuns() {
        let text = "Para one.\r\n\r\nPara two.\n\n\n\nPara three.\r\rPara four."
        let paras = BookChunking.splitParagraphs(text)
        XCTAssertEqual(paras, ["Para one.", "Para two.", "Para three.", "Para four."])
    }

    func testSplitParagraphsDropsEmptyRuns() {
        XCTAssertEqual(BookChunking.splitParagraphs("\n\n\n\n"), [])
        XCTAssertEqual(BookChunking.splitParagraphs("Only one paragraph."), ["Only one paragraph."])
    }

    func testSplitSentencesCollapsesSoftWrapsBeforeSplitting() {
        // A sentence soft-wrapped across a newline is NOT split at the line break; only sentence-final
        // punctuation followed by whitespace splits.
        let text = "The valley was\nwide and green. The river\nran slowly."
        let sentences = BookChunking.splitSentences(text)
        XCTAssertEqual(sentences.count, 2)
        XCTAssertEqual(sentences[0], "The valley was wide and green.")
        XCTAssertEqual(sentences[1], "The river ran slowly.")
    }

    func testCollapseWhitespaceTrimsAndSquashes() {
        XCTAssertEqual(BookChunking.collapseWhitespace("  a \n\t b   c  "), "a b c")
        XCTAssertEqual(BookChunking.collapseWhitespace("\n\n"), "")
    }
}
