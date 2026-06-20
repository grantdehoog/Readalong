import Foundation
import CoreGraphics

// NOTE: PDFKit is NOT available on tvOS (it's iOS/macOS/visionOS only) — linking it crashes the
// app at launch on a real Apple TV with "Library not loaded: …/PDFKit.framework". We therefore
// extract PDF text with **CoreGraphics** (`CGPDFDocument` + `CGPDFScanner`), which IS part of the
// tvOS SDK and present on device. Text-show operators (Tj/TJ/'/") are scanned per page and their
// strings decoded via `CGPDFStringCopyTextString`. It's best-effort: clean text PDFs extract well;
// PDFs with custom font encodings/CMaps may decode poorly — which the `.empty`/garbled coverage
// check below catches so the user is steered to a .txt or the on-computer pipeline.

/// Turns an uploaded source file (.txt or .pdf) into book text, with the **text-coverage warning**
/// the brief requires: a PDF that's image-only/scanned has no selectable text to narrate (we do no
/// OCR), so we detect that heuristically and warn the user before they spend anything.
///
/// Pure-ish: PDF parsing uses CoreGraphics (`CGPDFDocument`); the coverage math is a separate pure
/// function (`coverage(forText:pageCount:)`) so it's unit-testable without a real PDF. Plain text is
/// taken as-is.
enum BookSource {

    /// What we extracted, plus the coverage assessment.
    struct Parsed {
        var text: String
        /// nil for plain text; the PDF's page count when from a PDF (drives the per-page heuristic).
        var pageCount: Int?
        var coverage: Coverage
        /// Convenience: characters of usable (whitespace-trimmed) text.
        var charCount: Int { text.count }
    }

    /// The result of judging whether there's enough real text to narrate.
    enum Coverage: Equatable {
        /// Looks fine — proceed.
        case ok
        /// Extraction yielded (almost) nothing — empty or garbled.
        case empty
        /// A PDF with many pages but low average text density: likely scanned/image-only. Carries
        /// the measured chars/page and page count for a precise message.
        case lowDensity(charsPerPage: Int, pages: Int)

        /// A clear, user-facing warning string (nil when `.ok`). The UI shows this and still lets
        /// the user proceed or cancel (per the brief — we never silently block).
        var warning: String? {
            switch self {
            case .ok:
                return nil
            case .empty:
                return "We couldn't read any text from this file. If it's a scanned PDF (just images of pages), it has no selectable text to narrate — Readalong doesn't do OCR. Use a PDF or .txt with real, selectable text."
            case .lowDensity(let cpp, let pages):
                return "This PDF has \(pages) pages but only about \(cpp) characters of text per page — it looks scanned or image-only. Narration needs real, selectable text (no OCR), so most of it may produce no audio. You can continue with whatever text was found, or cancel and use a text-based PDF or a .txt file."
            }
        }

        /// Whether the warning should read as a hard problem (empty) vs. a caution (low density).
        var isBlockingLevel: Bool { self == .empty }
    }

    /// Heuristic threshold: fewer than this many characters per page (averaged) on a multi-page PDF
    /// reads as image-only/scanned. The brief suggests ~100 chars/page.
    static let minCharsPerPage = 100
    /// Don't apply the per-page heuristic to tiny PDFs (a 1–2 page cover/poster legitimately has
    /// little text); only flag when there are enough pages for the average to be meaningful.
    static let minPagesForDensityCheck = 3

    enum SourceError: LocalizedError {
        case unreadable
        case unsupported(String)
        case pdfOpenFailed
        var errorDescription: String? {
            switch self {
            case .unreadable:          return "That file couldn't be read."
            case .unsupported(let e):  return "Unsupported file type “.\(e)”. Send a .txt or .pdf."
            case .pdfOpenFailed:       return "That PDF couldn't be opened. It may be corrupt or password-protected."
            }
        }
    }

    /// Parse a staged file by extension. Plain text → decoded directly; PDF → CoreGraphics text per page.
    static func parse(fileURL: URL) throws -> Parsed {
        let ext = fileURL.pathExtension.lowercased()
        switch ext {
        case "txt", "text", "md", "markdown":
            guard let data = try? Data(contentsOf: fileURL) else { throw SourceError.unreadable }
            return parsePlainText(data)
        case "pdf":
            return try parsePDF(fileURL: fileURL)
        default:
            throw SourceError.unsupported(ext)
        }
    }

    /// Parse already-loaded bytes given a filename hint (used by the upload-mode adoption path,
    /// which holds the bytes in memory). Falls back to PDF if the bytes start with `%PDF`.
    static func parse(data: Data, fileName: String) throws -> Parsed {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if ext == "pdf" || data.starts(with: Array("%PDF".utf8)) {
            guard let provider = CGDataProvider(data: data as CFData),
                  let doc = CGPDFDocument(provider) else { throw SourceError.pdfOpenFailed }
            return parse(pdf: doc)
        }
        if ext == "txt" || ext == "text" || ext == "md" || ext == "markdown" || ext.isEmpty {
            return parsePlainText(data)
        }
        throw SourceError.unsupported(ext)
    }

    // MARK: - Plain text

    static func parsePlainText(_ data: Data) -> Parsed {
        // Try UTF-8, then a permissive fallback so a Latin-1/UTF-16 file still reads.
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(decoding: data, as: UTF8.self)
        let cleaned = normalize(text)
        let coverage: Coverage = isGarbledOrEmpty(cleaned) ? .empty : .ok
        return Parsed(text: cleaned, pageCount: nil, coverage: coverage)
    }

    // MARK: - PDF (CoreGraphics — tvOS-safe; PDFKit is unavailable on tvOS)

    static func parsePDF(fileURL: URL) throws -> Parsed {
        guard let doc = CGPDFDocument(fileURL as CFURL) else { throw SourceError.pdfOpenFailed }
        return parse(pdf: doc)
    }

    /// Extract text per page from a `CGPDFDocument` and assess coverage. Scans each page's content
    /// stream for the text-show operators and concatenates the decoded strings, separating pages with
    /// a blank line so chapter/paragraph splitting still works. (CGPDF pages are 1-indexed.)
    /// VERIFY ON DEVICE: PDF text extraction quality varies by PDF; confirm a real text-based PDF
    /// extracts cleanly and a scanned one trips the `.lowDensity`/`.empty` warning on hardware.
    static func parse(pdf doc: CGPDFDocument) -> Parsed {
        let pageCount = doc.numberOfPages
        var pieces: [String] = []
        pieces.reserveCapacity(pageCount)
        if pageCount >= 1 {
            for i in 1...pageCount {       // CGPDF pages are 1-indexed
                if let page = doc.page(at: i) { pieces.append(extractText(from: page)) }
            }
        }
        // Join pages with a paragraph break so page boundaries don't fuse paragraphs together.
        let joined = pieces.joined(separator: "\n\n")
        let cleaned = normalize(joined)
        let cov = coverage(forText: cleaned, pageCount: pageCount)
        return Parsed(text: cleaned, pageCount: pageCount, coverage: cov)
    }

    /// Scan one page's content stream and return its concatenated show-text strings. Uses a
    /// `CGPDFScanner` with callbacks for the text operators (`Tj`, `TJ`, `'`, `"`, `T*`); the
    /// callbacks write into a `PDFTextSink` passed as the scanner's `info` pointer.
    private static func extractText(from page: CGPDFPage) -> String {
        let sink = PDFTextSink()
        guard let table = CGPDFOperatorTableCreate() else { return "" }
        CGPDFOperatorTableSetCallback(table, "Tj", pdfOpShowText)
        CGPDFOperatorTableSetCallback(table, "TJ", pdfOpShowTextArray)
        CGPDFOperatorTableSetCallback(table, "'", pdfOpNextLineShowText)
        CGPDFOperatorTableSetCallback(table, "\"", pdfOpNextLineShowText)
        CGPDFOperatorTableSetCallback(table, "T*", pdfOpNextLine)
        let stream = CGPDFContentStreamCreateWithPage(page)
        let info = Unmanaged.passUnretained(sink).toOpaque()
        let scanner = CGPDFScannerCreate(stream, table, info)
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFContentStreamRelease(stream)
        CGPDFOperatorTableRelease(table)
        return sink.text
    }

    // MARK: - Coverage heuristic (pure — unit-tested)

    /// Judge text coverage for a PDF: empty/garbled → `.empty`; multi-page with low chars/page →
    /// `.lowDensity`; otherwise `.ok`. Pulled out as a pure function (no PDFKit) so the heuristic is
    /// testable directly with strings + a page count.
    static func coverage(forText text: String, pageCount: Int) -> Coverage {
        let usable = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isGarbledOrEmpty(usable) { return .empty }
        guard pageCount >= minPagesForDensityCheck else { return .ok }
        let charsPerPage = usable.count / max(1, pageCount)
        if charsPerPage < minCharsPerPage {
            return .lowDensity(charsPerPage: charsPerPage, pages: pageCount)
        }
        return .ok
    }

    /// True when extraction effectively failed: empty, or so little/so non-letter that it's noise.
    /// (A scanned PDF often yields a handful of stray glyphs or nothing.)
    static func isGarbledOrEmpty(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count < 20 { return true }
        // Require a reasonable fraction of letters — pure symbol/whitespace soup reads as garbled.
        let letters = t.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        let ratio = Double(letters) / Double(t.count)
        return ratio < 0.35
    }

    // MARK: - Author / title auto-extraction (pure — unit-tested)
    //
    // Best-effort: scan the top of the extracted text (works for .txt and the CGPDF-extracted PDF
    // text alike) for the conventional "by <Name>" / "<Title>\nby <Name>" / "Author: <Name>" cues.
    // Deliberately conservative — when nothing matches confidently we return nil and the field is
    // left for the user, rather than guessing wildly off a random capitalized line.

    /// How many leading lines to consider as the title/author block. Title pages and headers put the
    /// author near the very top; going deeper invites false positives from body prose.
    private static let frontMatterLineScan = 40

    /// Best-effort author from the uploaded content. Recognizes:
    ///   • a line "by Jane Q. Author" (the most common form),
    ///   • an "Author: Jane Author" / "Written by …" labeled line,
    ///   • a trailing "… by Jane Author" on the same line as the title.
    /// Returns a cleaned name, or nil when nothing reads like an author. Pure + testable.
    static func guessAuthor(fromText text: String) -> String? {
        for rawLine in topLines(of: text) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            // "Author:" / "Written by:" labeled line → take the remainder.
            if let name = matchAuthorLabel(line), let v = validatedName(name) { return v }

            // A line that is exactly "by <Name>" (optionally after a title + dash).
            if let name = matchByLine(line), let v = validatedName(name) { return v }
        }
        return nil
    }

    /// Best-effort title from the uploaded content: the first substantial top line that isn't a
    /// "by <author>" line, an author label, a generic front-matter word, or publisher/imprint
    /// boilerplate ("PENGUIN BOOKS"). Returns nil if the top is unusable (so the caller keeps its
    /// dependable filename-derived default). Pure + testable.
    static func guessTitle(fromText text: String) -> String? {
        for rawLine in topLines(of: text) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.count >= 2, line.count <= 90 else { continue }
            // Skip author cues and generic section words — they're never the title.
            if matchByLine(line) != nil || matchAuthorLabel(line) != nil { continue }
            if isGenericFrontMatterWord(line) { continue }
            // Skip publisher/imprint lines — common at the very top of a PDF's extracted front matter
            // ("PENGUIN BOOKS", "VINTAGE", "A Signet Book") and never the actual title.
            if isPublisherBoilerplate(line) { continue }
            // Skip lines that read like a sentence/body paragraph (end in sentence punctuation and
            // are wordy) — a title is a short noun phrase, not prose.
            let words = line.split(whereSeparator: { $0.isWhitespace })
            if words.count > 12 { continue }
            if line.hasSuffix(".") && words.count > 6 { continue }
            // Require at least one letter so a stray number/divider isn't taken as the title.
            guard line.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else { continue }
            return BookChunking.collapseWhitespace(line)
        }
        return nil
    }

    /// A human, editable title derived from the uploaded FILE NAME — the most dependable source when
    /// the in-text heuristic comes up empty (a garbled scanned-PDF front matter like
    /// "PENGUIN BOOKS EAST OF EDE!…" defeats `guessTitle`, but the upload still carries the real name
    /// "East of Eden.pdf"). Strips the extension, turns separators (`_`, `-`, `.`) into spaces,
    /// collapses runs of whitespace, drops a leading order/index number ("01 East of Eden" →
    /// "East of Eden"), and title-cases an all-lower/all-upper name (leaving mixed-case names as-is so
    /// "iPhone" / "WALL-E"-style intent isn't flattened). Returns nil when nothing usable remains (so
    /// the caller can fall back to a generic default). Pure + testable.
    static func titleFromFileName(_ fileName: String) -> String? {
        var s = (fileName as NSString).lastPathComponent
        // A leading-dot, extension-only name like ".pdf" has no real title — NSString reports it as
        // having no extension, so handle it explicitly (it would otherwise become the title "Pdf").
        let knownExts: Set<String> = ["pdf", "txt", "text", "md", "markdown", "epub"]
        if s.hasPrefix("."), knownExts.contains(String(s.dropFirst()).lowercased()) {
            return nil
        }
        s = (s as NSString).deletingPathExtension   // drop a normal "name.ext" extension
        // Normalize separators to spaces.
        s = s.replacingOccurrences(of: "_", with: " ")
             .replacingOccurrences(of: "-", with: " ")
             .replacingOccurrences(of: ".", with: " ")
        s = BookChunking.collapseWhitespace(s)
        guard !s.isEmpty else { return nil }

        // Drop a leading order/index number ("01 East of Eden", "1. The Book") — but only when more
        // text follows, so a file literally named "1984" keeps its (numeric) title.
        if let re = try? NSRegularExpression(pattern: #"^\d{1,4}[ .)\-]+(?=\S)"#) {
            let ns = s as NSString
            s = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length),
                                            withTemplate: "")
            s = s.trimmingCharacters(in: .whitespaces)
        }
        guard !s.isEmpty else { return nil }

        // Title-case only when the name is uniformly cased (all lower or all upper) — preserve an
        // intentionally mixed-case name. Small joining words stay lowercase except at the start.
        let hasUpper = s.unicodeScalars.contains { CharacterSet.uppercaseLetters.contains($0) }
        let hasLower = s.unicodeScalars.contains { CharacterSet.lowercaseLetters.contains($0) }
        if hasUpper != hasLower { s = titleCased(s) }   // uniform case → prettify
        return s.isEmpty ? nil : s
    }

    /// Resolve the title to auto-fill at import, in PRECEDENCE order — pure + testable so the rule the
    /// Create sheet's `prefillMetadata` follows is verified directly:
    ///   1. the on-device cleaner's `llmTitle` (it reads the whole, de-garbled front matter and is far
    ///      more reliable than the regex heuristic) — when non-empty,
    ///   2. else a confident in-text `guessTitle`,
    ///   3. else the cleaned-up uploaded `titleFromFileName` (the dependable fallback when extraction
    ///      garbles the title page),
    ///   4. else a generic default.
    /// A blank/whitespace `llmTitle` is treated as absent so it never wins over the heuristics.
    static func resolveTitle(llmTitle: String?, text: String, fileName: String,
                             default fallback: String = "Untitled book") -> String {
        trimmedNonEmpty(llmTitle)
            ?? guessTitle(fromText: text)
            ?? titleFromFileName(fileName)
            ?? fallback
    }

    /// Resolve the author to auto-fill at import, in PRECEDENCE order (pure + testable): the cleaner's
    /// `llmAuthor` when non-empty, else the in-text `guessAuthor`, else nil (author is optional — the
    /// field is left blank when nothing reads like an author). A blank/whitespace `llmAuthor` is absent.
    static func resolveAuthor(llmAuthor: String?, text: String) -> String? {
        trimmedNonEmpty(llmAuthor) ?? guessAuthor(fromText: text)
    }

    /// A trimmed, non-empty copy of an optional string, or nil — so a blank/whitespace value is treated
    /// as absent throughout the metadata resolvers.
    private static func trimmedNonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// Title-case a string, keeping short joining words ("of", "the", "and"…) lowercase unless they
    /// lead. Used for cleaning a uniformly-cased filename into a readable book title.
    private static func titleCased(_ s: String) -> String {
        let small: Set<String> = ["a", "an", "and", "as", "at", "but", "by", "for", "from", "in",
                                  "into", "nor", "of", "on", "onto", "or", "the", "to", "vs", "with"]
        let words = s.split(separator: " ", omittingEmptySubsequences: true)
        return words.enumerated().map { idx, w -> String in
            let lower = w.lowercased()
            if idx != 0 && idx != words.count - 1 && small.contains(lower) { return lower }
            return lower.prefix(1).uppercased() + lower.dropFirst()
        }.joined(separator: " ")
    }

    /// Publisher / imprint boilerplate that shows up atop extracted PDF front matter and is never the
    /// book title. Matched on the lowercased, punctuation-trimmed line.
    private static func isPublisherBoilerplate(_ line: String) -> Bool {
        let lowered = line.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .,:;-—–"))
        let imprints: Set<String> = ["penguin books", "penguin classics", "penguin", "vintage",
                                     "vintage books", "vintage international", "anchor books", "anchor",
                                     "random house", "knopf", "alfred a. knopf", "signet", "a signet book",
                                     "bantam books", "bantam", "doubleday", "harpercollins", "harper",
                                     "macmillan", "scribner", "simon & schuster", "viking", "viking press",
                                     "faber and faber", "faber & faber", "everyman's library"]
        if imprints.contains(lowered) { return true }
        // "Published by …" / "A … Book" / "… Press" / "… Publishing" lines.
        if lowered.hasPrefix("published by ") { return true }
        if lowered.hasSuffix(" press") || lowered.hasSuffix(" publishing") { return true }
        return false
    }

    /// The first `frontMatterLineScan` non-trivial lines of the text (already newline-split).
    private static func topLines(of text: String) -> [String] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        return Array(lines.prefix(frontMatterLineScan))
    }

    /// "by Jane Author", "Title — by Jane Author", or "Title by Jane Author" → "Jane Author". The
    /// "by" must be a standalone word (so "baby"/"abyss" don't match) and may be preceded by a title
    /// on the same line. Returns the name part, unvalidated (the caller validates it as a real name —
    /// that's what rejects "by the time he arrived…" style prose).
    private static func matchByLine(_ line: String) -> String? {
        let pattern = #"(?i)^(?:.{0,80}\s)?by\s+(.{2,60})$"#
        return firstGroup(pattern, in: line)
    }

    /// "Author: …", "Written by …", "Authored by …" → the name remainder, unvalidated.
    private static func matchAuthorLabel(_ line: String) -> String? {
        let pattern = #"(?i)^(?:author|authors|written by|authored by|by author)[\s:.-]+(.{2,60})$"#
        return firstGroup(pattern, in: line)
    }

    /// Common standalone front-matter words that are never a book title.
    private static func isGenericFrontMatterWord(_ line: String) -> Bool {
        let lowered = line.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .:-—–"))
        let generic: Set<String> = ["table of contents", "contents", "copyright", "all rights reserved",
                                    "dedication", "acknowledgements", "acknowledgments", "preface",
                                    "foreword", "introduction", "prologue", "title page", "about the author"]
        return generic.contains(lowered)
    }

    /// Validate a candidate author name: 1–4 words, mostly letters, looks like a personal name and not
    /// a sentence fragment. Trims trailing punctuation. Returns the cleaned name or nil.
    static func validatedName(_ candidate: String) -> String? {
        var name = candidate.trimmingCharacters(in: .whitespaces)
        // Strip a trailing sentence period or stray punctuation, and any wrapping quotes.
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:\"'“”"))
        name = BookChunking.collapseWhitespace(name)
        guard !name.isEmpty, name.count <= 60 else { return nil }
        let words = name.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard (1...5).contains(words.count) else { return nil }
        // Reject sentence-ending punctuation (a name doesn't shout or ask). A period is allowed — it
        // appears in initials ("J. R. R. Tolkien") — so only "!"/"?" disqualify here.
        if name.contains(where: { "!?".contains($0) }) { return nil }
        // Mostly letters (allow spaces, periods in initials, hyphens, apostrophes).
        let allowed = CharacterSet.letters.union(CharacterSet(charactersIn: " .-'’"))
        guard name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        let letters = name.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letters >= 2 else { return nil }
        // Names are capitalized: the first word must start with an uppercase letter.
        guard words.first?.first?.isUppercase == true else { return nil }
        return name
    }

    /// First capture group of `pattern` against `line`, or nil.
    private static func firstGroup(_ pattern: String, in line: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = line as NSString
        guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    // MARK: - Normalization

    /// Tidy extracted text: normalize line endings, drop trailing spaces, and collapse 3+ blank lines
    /// to a single paragraph break so paragraph chunking behaves. Conservative — it never reflows real
    /// paragraphs into one blob (blank-line breaks are preserved).
    ///
    /// Deliberately does NO word-level repair. It used to glue line-break hyphens ("exam-\nple" →
    /// "example"), but deciding whether a split is a broken word or a genuine compound ("well-\nknown"
    /// stays "well-known") is a SYNTAX-correction judgment — left ENTIRELY to the on-device cleaning
    /// LLM (`/v1/clean`), per the rule that only the model fixes the text. This is purely whitespace.
    static func normalize(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\r\n", with: "\n")
                   .replacingOccurrences(of: "\r", with: "\n")
        // Strip trailing spaces/tabs at line ends.
        s = regexReplace(s, #"[ \t]+\n"#, "\n")
        // Collapse 3+ consecutive newlines to exactly two (one blank line = paragraph break).
        s = regexReplace(s, #"\n{3,}"#, "\n\n")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func regexReplace(_ s: String, _ pattern: String, _ template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        return re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length),
                                           withTemplate: template)
    }
}

// MARK: - CGPDF text-scanner support
//
// File-scope because the scanner callbacks are passed to CoreGraphics as C function pointers
// (`@convention(c)`), which can only be non-capturing top-level functions. They receive the page's
// `PDFTextSink` back through the scanner's opaque `info` pointer and append decoded text to it.

/// Accumulator the C scanner callbacks append into, handed to `CGPDFScannerCreate` as `info`.
private final class PDFTextSink {
    var text = String()
    /// Append a decoded `CGPDFString`. `CGPDFStringCopyTextString` handles the common PDF text
    /// encodings; strings it can't decode contribute nothing (the garbled/empty coverage check
    /// then flags the page so the user is warned).
    func append(_ pdfString: CGPDFStringRef) {
        if let cf = CGPDFStringCopyTextString(pdfString) { text.append(cf as String) }
    }
}

/// `Tj` — show one string (a single string operand on the stack).
private func pdfOpShowText(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let info else { return }
    let sink = Unmanaged<PDFTextSink>.fromOpaque(info).takeUnretainedValue()
    var s: CGPDFStringRef?
    if CGPDFScannerPopString(scanner, &s), let s { sink.append(s) }
}

/// `TJ` — show an array of strings interleaved with kerning numbers. A large negative number is a
/// word gap, so emit a space to keep adjacent runs from fusing ("the""end" → "the end").
private func pdfOpShowTextArray(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let info else { return }
    let sink = Unmanaged<PDFTextSink>.fromOpaque(info).takeUnretainedValue()
    var arr: CGPDFArrayRef?
    guard CGPDFScannerPopArray(scanner, &arr), let arr else { return }
    for i in 0..<CGPDFArrayGetCount(arr) {
        var s: CGPDFStringRef?
        if CGPDFArrayGetString(arr, i, &s), let s { sink.append(s); continue }
        var num: CGPDFReal = 0
        if CGPDFArrayGetNumber(arr, i, &num), num < -120,
           let last = sink.text.last, !last.isWhitespace {
            sink.text.append(" ")
        }
    }
}

/// `'` and `"` — advance to the next line, then show a string. (`"` also has two leading numeric
/// operands which we don't need.) Emit a newline, then the string.
private func pdfOpNextLineShowText(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let info else { return }
    let sink = Unmanaged<PDFTextSink>.fromOpaque(info).takeUnretainedValue()
    if let last = sink.text.last, !last.isNewline { sink.text.append("\n") }
    var s: CGPDFStringRef?
    if CGPDFScannerPopString(scanner, &s), let s { sink.append(s) }
}

/// `T*` — move to the next line (no operands). Preserve as a newline.
private func pdfOpNextLine(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let info else { return }
    let sink = Unmanaged<PDFTextSink>.fromOpaque(info).takeUnretainedValue()
    if let last = sink.text.last, !last.isNewline { sink.text.append("\n") }
}
