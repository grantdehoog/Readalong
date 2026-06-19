import Foundation

/// Approximate **wall-clock time** to generate a book (or one chapter), shown next to the cost in
/// the Setup/Chapters stages. Pure and network-free so it's unit-testable and matches what the user
/// will actually wait through.
///
/// The model is deliberately simple and honest (the brief: "keep it approximate; don't over-promise"):
/// generation synthesizes one TTS chunk at a time (see `BookGenerator`), so the dominant cost is
/// `chunkCount × per-chunk synthesis time`. Each chunk is a paragraph-ish DashScope call whose
/// round-trip is on the order of a couple of seconds; real latency varies with chunk length, network,
/// and provider load, so we quote a **range** (low…high) and round it, e.g. "≈ 6–8 min".
enum BookTimeEstimator {

    /// Approximate seconds for a single TTS chunk's synthesis round-trip — the low and high ends of
    /// the quoted range. A short paragraph returns near the low end; a near-cap chunk near the high
    /// end. These are intentionally conservative ballparks (see the doc note), not a guarantee.
    static let perChunkSecondsLow: Double = 2.0
    static let perChunkSecondsHigh: Double = 3.5

    /// Small fixed per-chapter overhead (assembling + writing the package) folded into the estimate.
    static let perChapterOverheadSeconds: Double = 1.5

    /// A low/high time estimate in seconds for some number of synthesis chunks across some number of
    /// chapters. Negative inputs clamp to zero; zero chunks ⇒ zero time.
    struct Estimate: Equatable {
        var lowSeconds: Double
        var highSeconds: Double
        var chunkCount: Int
    }

    /// Average characters per synthesis chunk, for the CHEAP estimate. Real chunking packs paragraphs
    /// up to `defaultMaxChars`, but a chunk usually lands well under the cap (it stops at a paragraph
    /// boundary), so a mid-range average gives a closer chunk count than dividing by the hard cap.
    static let approxCharsPerChunk = 1_200

    /// A cheap chunk-count approximation from a character count — used on hot render paths (the
    /// Chapters stage's per-row + summary time hints) where actually chunking every chapter's full
    /// text on each view update would hitch. The Setup stage uses the exact `forChapterTexts` path.
    static func approxChunkCount(forChars chars: Int) -> Int {
        let c = max(0, chars)
        guard c > 0 else { return 0 }
        return max(1, Int((Double(c) / Double(approxCharsPerChunk)).rounded(.up)))
    }

    /// Cheap time estimate from a character count (see `approxChunkCount`).
    static func estimate(forChars chars: Int, chapterCount: Int = 1) -> Estimate {
        estimate(chunkCount: approxChunkCount(forChars: chars), chapterCount: chapterCount)
    }

    /// Estimate generation time directly from a known chunk + chapter count (the cheap path the UI
    /// uses once it has already chunked the text for the cost preview).
    static func estimate(chunkCount: Int, chapterCount: Int = 1) -> Estimate {
        let chunks = max(0, chunkCount)
        let chapters = max(0, chapterCount)
        guard chunks > 0 else { return Estimate(lowSeconds: 0, highSeconds: 0, chunkCount: 0) }
        let overhead = Double(chapters) * perChapterOverheadSeconds
        let low = Double(chunks) * perChunkSecondsLow + overhead
        let high = Double(chunks) * perChunkSecondsHigh + overhead
        return Estimate(lowSeconds: low, highSeconds: high, chunkCount: chunks)
    }

    /// Estimate generation time for raw chapter texts by chunking each the same way `BookGenerator`
    /// does, then summing. This is the source of truth for the whole-book figure.
    static func estimate(forChapterTexts texts: [String],
                         maxChars: Int = BookChunking.defaultMaxChars) -> Estimate {
        let totalChunks = texts.reduce(0) { $0 + BookChunking.paragraphChunks($1, maxChars: maxChars).count }
        return estimate(chunkCount: totalChunks, chapterCount: texts.count)
    }

    /// Estimate generation time for a single chapter's text.
    static func estimate(forChapterText text: String,
                         maxChars: Int = BookChunking.defaultMaxChars) -> Estimate {
        estimate(forChapterTexts: [text], maxChars: maxChars)
    }

    // MARK: - Formatting

    /// A friendly, approximate duration range for display: "≈ 6–8 min", "≈ 45 sec", "≈ 1 hr 10 min".
    /// Collapses to a single value when the rounded low and high coincide. Always prefixed "≈" and
    /// labeled to read as an estimate.
    static func friendlyString(_ e: Estimate) -> String {
        guard e.chunkCount > 0, e.highSeconds > 0 else { return "—" }
        // Under a minute: quote seconds rounded to the nearest 5 so it doesn't read falsely precise.
        if e.highSeconds < 60 {
            let lo = roundUpTo(e.lowSeconds, step: 5)
            let hi = roundUpTo(e.highSeconds, step: 5)
            return lo == hi ? "≈ \(hi) sec" : "≈ \(lo)–\(hi) sec"
        }
        let lo = clockString(ceilToMinute(e.lowSeconds))
        let hi = clockString(ceilToMinute(e.highSeconds))
        return lo == hi ? "≈ \(hi)" : "≈ \(lo)–\(hi)"
    }

    /// Round `seconds` UP to the next whole minute (so an estimate never under-promises).
    private static func ceilToMinute(_ seconds: Double) -> Int { Int((seconds / 60).rounded(.up)) }

    /// Round `value` up to the nearest `step`.
    private static func roundUpTo(_ value: Double, step: Int) -> Int {
        let s = max(1, step)
        return Int((value / Double(s)).rounded(.up)) * s
    }

    /// Render whole minutes as "45 min" or "1 hr 10 min" / "2 hr". When both ends of a range land in
    /// the same hour, `friendlyString` shows the bare "min" on each end via this on each value.
    private static func clockString(_ minutes: Int) -> String {
        let m = max(0, minutes)
        if m < 60 { return "\(m) min" }
        let h = m / 60, rem = m % 60
        return rem == 0 ? "\(h) hr" : "\(h) hr \(rem) min"
    }
}
