import XCTest
@testable import Readalong

/// Audit tests (Agent 2) for `CostEstimator` edges the existing `CreateTests` leaves open: the
/// USD-formatting precision thresholds (so a sub-cent test synth never reads as a misleading "$0.00"),
/// the token-count floor/zero-guards, and degenerate `estimateBook` inputs. The core rate math is
/// already covered; this pins the rounding/formatting + clamps so they can't silently regress.
final class Audit_CostEstimatorTests: XCTestCase {

    // MARK: - formatUSD precision boundaries

    func testFormatUSDShowsFourDecimalsBelowOneCent() {
        // A sub-cent amount (a one-line test synth) shows 4 dp so it isn't a misleading "$0.00".
        XCTAssertEqual(CostEstimator.formatUSD(0.0003), "$0.0003")
        XCTAssertEqual(CostEstimator.formatUSD(0.0099), "$0.0099")
    }

    func testFormatUSDShowsTwoDecimalsAtOrAboveOneCent() {
        XCTAssertEqual(CostEstimator.formatUSD(0.01), "$0.01")
        XCTAssertEqual(CostEstimator.formatUSD(1.5), "$1.50")
        XCTAssertEqual(CostEstimator.formatUSD(12.3456), "$12.35")
    }

    func testFormatUSDClampsNegativeToZero() {
        // A negative amount can never appear; it clamps to the plain "$0.00" form.
        XCTAssertEqual(CostEstimator.formatUSD(-5), "$0.00")
        XCTAssertEqual(CostEstimator.formatUSD(0), "$0.00")
    }

    // MARK: - Token estimation floor + guards

    func testEstimateTokensFloorsToWholeTokens() {
        // 10 chars / 4 = 2.5 → floored to 2 (matches Python int() truncation).
        XCTAssertEqual(CostEstimator.estimateTokens(fromChars: 10), 2)
        XCTAssertEqual(CostEstimator.estimateTokens(fromChars: 8), 2)
        XCTAssertEqual(CostEstimator.estimateTokens(fromChars: 3), 0)   // below one token's worth
    }

    func testEstimateTokensClampsNegativeAndGuardsZeroDivisor() {
        XCTAssertEqual(CostEstimator.estimateTokens(fromChars: -100), 0)
        XCTAssertEqual(CostEstimator.estimateTokens(fromChars: 1000, charsPerToken: 0), 0)   // no divide-by-zero
        XCTAssertEqual(CostEstimator.estimateTokens(fromChars: 1000, charsPerToken: -4), 0)
    }

    // MARK: - estimateBook degenerate inputs

    func testEstimateBookEmptyTextIsAllZero() {
        let e = CostEstimator.estimateBook(text: "")
        XCTAssertEqual(e.chars, 0)
        XCTAssertEqual(e.estTTS, 0, accuracy: 1e-12)
        XCTAssertEqual(e.estLLM, 0, accuracy: 1e-12)
        XCTAssertEqual(e.subtotal, 0, accuracy: 1e-12)
        XCTAssertEqual(e.totalWithMarkup, 0, accuracy: 1e-12)
    }

    func testEstimateBookSubtotalIsTTSPlusLLMAndMarkupComposes() {
        let e = CostEstimator.estimateBook(text: String(repeating: "x", count: 10_000))
        XCTAssertEqual(e.subtotal, e.estTTS + e.estLLM, accuracy: 1e-12)
        XCTAssertEqual(e.totalWithMarkup, e.subtotal * (1 + CostEstimator.markupPct), accuracy: 1e-12)
        // TTS dominates a book's cost (the precise, character-based figure).
        XCTAssertGreaterThan(e.estTTS, e.estLLM)
    }

    // MARK: - estimateBook honors a custom markup

    func testEstimateBookCustomMarkup() {
        let e = CostEstimator.estimateBook(text: "Some words here.", markupPct: 0.0)
        XCTAssertEqual(e.totalWithMarkup, e.subtotal, accuracy: 1e-12)   // 0% markup → no surcharge
    }

    // MARK: - styled string carries the upcharge

    func testStyledEstimateStringIncludesUpchargeOverPlain() {
        // The styled (instruct-model) string applies the instruct upcharge before markup, so it reads
        // at least as high as the plain markup of the same character count.
        let styled = CostEstimator.styledTTSEstimateString(numChars: 200)
        XCTAssertTrue(styled.contains("incl. 20%"), styled)
        XCTAssertTrue(styled.hasPrefix("≈ $"), styled)
    }
}
