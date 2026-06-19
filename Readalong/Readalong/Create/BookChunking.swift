import Foundation

/// Pure text-splitting logic for book generation — a faithful Swift port of
/// `src/readalong/chunking.py`, so the tvOS Create tab chunks a book the same way the CLI does.
///
/// Two jobs, kept separate so each is independently testable without any I/O or network:
///   1. **Chapter splitting** (`splitIntoChapters`): break an uploaded book into chapters on
///      detected "Chapter N" / "Part N" headings (or treat the whole upload as one chapter when
///      there are none — the reasonable default the brief asks for).
///   2. **Paragraph chunking** (`paragraphChunks`): within a chapter, break the text into
///      paragraph-sized chunks under a sane per-TTS-call character cap (mirrors `_paragraph_chunks`
///      + `_sentence_chunks`), so each chunk is one DashScope synth and one timed `segment`.
///
/// Everything here is `static` + value-typed; `BookGenTests` exercises it directly.
enum BookChunking {

    /// Per-TTS-call character cap. Matches `chunking.py`'s `max_chars` default (4500): comfortably
    /// inside Qwen-TTS's input limit, and a paragraph-ish amount so timing stays paragraph-level
    /// (one `segment` per chunk, like the pipeline's `sync.json`).
    static let defaultMaxChars = 4500

    /// How a chapter's body became chapters. `.whole` = one chapter for the whole upload;
    /// `.headings` = split on detected chapter headings. The UI lets the user choose, defaulting
    /// to `.headings` when any are found, else `.whole`.
    ///
    /// `.headings` is listed FIRST so it's the recommended/primary choice in the picker. The two
    /// labels are deliberately blunt about the consequence (see `CreateBookSheet`): the user nearly
    /// generated a whole book as a single chapter because "one chapter" wasn't obviously a warning.
    enum SplitMode: String, CaseIterable, Identifiable {
        case headings, whole
        var id: String { rawValue }
        /// A short, plain label. The chapter-split label gets the detected count appended at the call
        /// site ("Split into chapters (detected 12)"); kept here without the number so it stays pure.
        var label: String {
            switch self {
            case .headings: return String(localized: "Split into chapters")
            case .whole:    return String(localized: "One single chapter (whole upload)")
            }
        }
        /// A plain-language caption spelling out what each choice does, shown under the picker so the
        /// consequence is unmistakable.
        var caption: String {
            switch self {
            case .headings:
                return String(localized: "Recommended. One chapter per detected heading, so you generate and listen chapter-by-chapter.")
            case .whole:
                return String(localized: "Generates the entire upload as one long chapter — usually NOT what you want for a full book.")
            }
        }
    }

    /// A chapter carved out of the uploaded text: a display title + its body text.
    struct RawChapter: Equatable {
        var title: String
        var text: String
        var chars: Int { text.count }
    }

    // MARK: - Chapter heading detection (hardened port of chunking.py CHAPTER_RE)
    //
    // Detection works line-by-line (not one big regex with capture groups) so it can combine several
    // independent heading shapes and still report each hit's exact character range + display title.
    // The brief asks for robustness WITHOUT over-splitting on every capitalized line, so we accept:
    //   • "Chapter"/"Chap."/"Section"/"Canto" + a number — Arabic ("Chapter 1"), Roman ("CHAPTER IV"),
    //     an ordinal word ("Chapter One"), or bare/punctuated ("Chapter 1.", "Chapter 1 — The River").
    //   • "Part"/"Book" + a number — the COARSE grouping level ("Part One", "BOOK III").
    //   • A bare numbered heading on its own short line: "1.", "12", "IV." — common in plain text.
    //   • A named front/back-matter section alone on a line: Prologue, Foreword, Preface,
    //     Introduction, Epilogue, Afterword, Conclusion, Appendix, Dedication, Acknowledg(e)ments.
    //   • A SHORT ALL-CAPS line ("THE RIVER") — a frequent untyped chapter title — but only when it's
    //     genuinely a title (few words, letters, not a sentence) so prose in caps doesn't trip it.
    // Everything is matched against the *trimmed* line and anchored to the whole line.
    //
    // CRUCIAL DISTINCTION (the East-of-Eden fix): a "Part" is NOT a "chapter". A novel like East of
    // Eden has 5 Parts that each contain many numbered Chapters. The user wants chapter-by-chapter
    // splitting, not 5 huge "parts". So every hit is tagged with a `Level` (`.part` vs `.chapter`),
    // and when BOTH levels are present we split on the FINER `.chapter` level (parts only group/label
    // the chapters). See `splitLevel(among:)` + `splitIntoChapters`.

    /// The granularity of a detected heading. `.part` is a coarse grouping ("Part One", "Book III");
    /// `.chapter` is the finer unit we prefer to split on ("Chapter 3", a bare "12", "THE RIVER", a
    /// named section). When both appear, the splitter uses `.chapter` boundaries and folds parts in as
    /// context labels — so a Parts+Chapters book splits into its real chapters, not its few parts.
    enum Level: Equatable { case part, chapter }

    /// One detected heading: its character range in the source `text` (the line, untrimmed for slice
    /// math), the cleaned title to show, and its `level` (part vs chapter) so the splitter can pick the
    /// finer unit when both are present.
    struct HeadingHit: Equatable {
        var range: NSRange        // the heading line's range within the source string
        var title: String         // display title (whitespace-collapsed)
        var level: Level = .chapter
    }

    // Shared numeral grammar: Roman/Arabic OR a *spelled-out* number word ("One", "Twenty-One"). The
    // number word is a fixed vocabulary (units/teens/tens, optionally hyphen/space-joined) rather than
    // "any word", so "Chapter and verse…" prose on a short line doesn't read as a heading.
    private static let numeralPattern: String = {
        let romanOrArabic = #"[ivxlcdm\d]+"#
        let unit = #"(?:one|two|three|four|five|six|seven|eight|nine)"#
        let teen = #"(?:ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen)"#
        let tens = #"(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)"#
        let numberWord = "(?:\(tens)(?:[ \\t-]\(unit))?|\(teen)|\(unit)(?:[ \\t-]?hundred(?:[ \\t-]\(tens))?(?:[ \\t-]\(unit))?)?|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)"
        return "(?:\(romanOrArabic)|\(numberWord))"
    }()
    private static let headingTrailing = #"(?:[ \t]*[-:—–.][ \t]*[^\n]{0,80}|[ \t]+[^\n]{0,80})?"#

    /// Build a "<label> <numeral>[ — Title]" anchored line regex for the given label alternation.
    private static func labeledHeadingRegex(label: String) -> NSRegularExpression {
        let pattern = "(?i)^[ \\t]*(\(label)[ \\t]+\(numeralPattern)\\.?\(headingTrailing))[ \\t]*$"
        return try! NSRegularExpression(pattern: pattern)
    }

    // "Chapter|Chap.|Section|Canto" + a numeral → the FINE `.chapter` level.
    private static let chapterHeading = labeledHeadingRegex(label: #"(?:chapter|chap\.?|section|canto)"#)
    // "Part|Book" + a numeral → the COARSE `.part` grouping level.
    private static let partHeading = labeledHeadingRegex(label: #"(?:part|book)"#)

    // A bare numbered heading alone on a short line: "1", "1.", "IV", "12 — The Storm". The Roman
    // form is UPPERCASE-only on purpose — a lone lowercase "i"/"v"/"x" is far more likely a word or
    // an initial than a chapter number, so requiring caps avoids over-splitting on prose.
    private static let bareNumberHeading: NSRegularExpression = {
        let pattern = #"^[ \t]*((?:\d{1,3}|[IVXLCDM]{1,7})\.?(?:[ \t]*[-:—–][ \t]*[^\n]{0,80})?)[ \t]*$"#
        return try! NSRegularExpression(pattern: pattern)
    }()

    // A named front/back-matter section alone on a line, optionally numbered ("Appendix B").
    private static let namedSectionHeading: NSRegularExpression = {
        let names = #"(?:prologue|epilogue|foreword|afterword|preface|introduction|conclusion|interlude|dedication|appendix|acknowledge?ments?)"#
        let pattern = "(?i)^[ \\t]*(\(names)(?:[ \\t]+[\\w-]{0,30})?)[ \\t]*$"
        return try! NSRegularExpression(pattern: pattern)
    }()

    /// Scan the text and return every detected heading, in document order, each tagged with its
    /// `level` (part vs chapter). The single source of truth for `detectsChapters`,
    /// `chapterHeadingCount`, `detectedChapterTitles`, and `splitIntoChapters`.
    ///
    /// A "Part"/"Book" line is `.part`; a "Chapter"/"Section"/"Canto" line, a named section, a bare
    /// number, or an all-caps title line is `.chapter` (the finer unit). The order of the checks
    /// matters: part vs chapter labels are tried before the looser bare-number / all-caps shapes so a
    /// "Part 1 — Beginnings" line is classified as a part, not a bare number.
    static func headingHits(in text: String) -> [HeadingHit] {
        let ns = text as NSString
        var hits: [HeadingHit] = []
        // Walk physical lines so each heading is judged on its own (and we keep its exact range for
        // the splitter). `lineRange` is the line's range within `text` (excluding the terminator).
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                               options: [.byLines, .substringNotRequired]) { _, lineRange, _, _ in
            let line = ns.substring(with: lineRange).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, line.count <= 80 else { return }   // headings are short lines

            if let m = firstMatch(partHeading, in: line) {
                hits.append(HeadingHit(range: lineRange, title: collapseWhitespace(m), level: .part))
            } else if let m = firstMatch(chapterHeading, in: line) {
                hits.append(HeadingHit(range: lineRange, title: collapseWhitespace(m), level: .chapter))
            } else if let m = firstMatch(namedSectionHeading, in: line) {
                hits.append(HeadingHit(range: lineRange, title: titleCasedNamed(collapseWhitespace(m)), level: .chapter))
            } else if let m = firstMatch(bareNumberHeading, in: line) {
                hits.append(HeadingHit(range: lineRange, title: bareNumberTitle(collapseWhitespace(m)), level: .chapter))
            } else if isAllCapsTitleLine(line) {
                hits.append(HeadingHit(range: lineRange, title: collapseWhitespace(line).capitalizedTitle, level: .chapter))
            }
        }
        return hits
    }

    /// Which heading level the splitter should break on, given all detected hits:
    ///   • both parts AND chapters present → `.chapter` (the FINER unit — East of Eden splits into its
    ///     real chapters, with parts folded in only as title context);
    ///   • only parts → `.part`;
    ///   • only chapters (or neither) → `.chapter`.
    /// Returns the level whose hits define the split boundaries.
    static func splitLevel(among hits: [HeadingHit]) -> Level {
        let hasChapter = hits.contains { $0.level == .chapter }
        return hasChapter ? .chapter : .part
    }

    /// Return the full match (group 1, or the whole match) of `re` against a single trimmed line.
    private static func firstMatch(_ re: NSRegularExpression, in line: String) -> String? {
        let ns = line as NSString
        guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let r = m.numberOfRanges > 1 && m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range
        return ns.substring(with: r)
    }

    /// A short ALL-CAPS line that reads like a title, not a shouted sentence. Requires: only
    /// letters/spaces/simple punctuation, at least one letter, no lowercase, ≤ 7 words, and it
    /// doesn't end like a sentence. Catches "THE RIVER", "PART ONE: DEPARTURE" without grabbing prose.
    static func isAllCapsTitleLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2, t.count <= 60 else { return false }
        // Must contain a letter and have NO lowercase letters.
        let hasLetter = t.unicodeScalars.contains { CharacterSet.letters.contains($0) }
        let hasLower = t.unicodeScalars.contains { CharacterSet.lowercaseLetters.contains($0) }
        guard hasLetter, !hasLower else { return false }
        // Only letters, digits, spaces, and a small punctuation set (titles use these; prose doesn't).
        let allowed = CharacterSet.letters.union(.decimalDigits)
            .union(CharacterSet(charactersIn: " '\"-:—–.,&()"))
        guard t.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        // Not too many words (a real title is short), and it shouldn't trail off like a sentence.
        let words = t.split(whereSeparator: { $0.isWhitespace })
        guard words.count <= 7 else { return false }
        if t.hasSuffix(".") && words.count > 4 { return false }   // long + period ≈ sentence
        return true
    }

    /// True if the text contains at least one detected chapter heading (drives the default split
    /// mode + the UI hint "N chapters detected").
    static func detectsChapters(in text: String) -> Bool { !headingHits(in: text).isEmpty }

    /// Number of chapters detection would actually SPLIT into (for the UI hint + preview count). This
    /// is the count at the chosen split level — for a Parts+Chapters book that's the number of
    /// CHAPTERS, not the few parts — so "detected N" matches what the user gets. Mirrors
    /// `splitBoundaries`, so the hint, the preview, and the real split always agree.
    static func chapterHeadingCount(in text: String) -> Int { splitBoundaries(in: text).count }

    /// The detected chapter titles in order — used by the Setup-stage PREVIEW so the user can judge
    /// the split before generating. Already level-filtered and part-prefixed (e.g.
    /// "Part One · Chapter 3"), computed from the same boundaries as the split, so the preview and the
    /// actual chapters always agree.
    static func detectedChapterTitles(in text: String) -> [String] {
        splitBoundaries(in: text).map { $0.title }
    }

    /// A heading we will actually split a chapter at: its start location in `text` and its final
    /// display title (already part-prefixed when splitting chapters inside parts).
    struct Boundary: Equatable { var location: Int; var title: String }

    /// Resolve the raw heading hits into the FINAL set of split boundaries for the chosen level.
    ///
    /// • When splitting on `.chapter` and parts also exist: each chapter boundary's title is prefixed
    ///   with the most recent enclosing part ("Part One · Chapter 3") so the user keeps the part as
    ///   context while the SPLIT happens per chapter. Part headings themselves are not boundaries —
    ///   their text flows into the chapters they contain.
    /// • When splitting on `.part` (no chapters found): the part headings are the boundaries.
    /// The single source of truth for the count, the preview, and `splitIntoChapters`.
    static func splitBoundaries(in text: String) -> [Boundary] {
        let hits = headingHits(in: text)
        guard !hits.isEmpty else { return [] }
        let level = splitLevel(among: hits)

        if level == .part {
            return hits.filter { $0.level == .part }
                .map { Boundary(location: $0.range.location, title: $0.title) }
        }

        // Chapter-level split: walk in order, remembering the current part so chapter titles carry it.
        var boundaries: [Boundary] = []
        var currentPart: String?
        for hit in hits {
            if hit.level == .part {
                currentPart = hit.title
                continue   // a part is a grouping, not a split point
            }
            let title: String
            if let part = currentPart, !part.isEmpty {
                title = "\(part) · \(hit.title)"   // e.g. "Part One · Chapter 3"
            } else {
                title = hit.title
            }
            boundaries.append(Boundary(location: hit.range.location, title: title))
        }
        return boundaries
    }

    // MARK: - Chapter splitting (mirrors _split_by_chapter)

    /// Split `text` into chapters. With `.whole`, returns a single chapter titled `wholeTitle`
    /// (the book title). With `.headings`, splits at the detected `splitBoundaries` — the FINER
    /// chapter level when a book has both parts and chapters (so East of Eden splits into its real
    /// chapters, each labeled with its part), or the parts when only parts exist. Any text before the
    /// first boundary becomes a "Front Matter" chapter (matches the Python prologue handling), unless
    /// it's just a stray heading line. If `.headings` is asked for but nothing is detected, falls back
    /// to one whole chapter so the user is never left with zero chapters.
    static func splitIntoChapters(_ text: String, mode: SplitMode, wholeTitle: String) -> [RawChapter] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let title = wholeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let bookTitle = title.isEmpty ? "Book" : title

        if mode == .whole { return [RawChapter(title: bookTitle, text: trimmed)] }

        let ns = text as NSString
        let boundaries = splitBoundaries(in: text)
        guard !boundaries.isEmpty else { return [RawChapter(title: bookTitle, text: trimmed)] }

        var chapters: [RawChapter] = []

        // Text before the first boundary → "Front Matter" — but only if it carries real content, not
        // just a stray heading line (e.g. a lone "Part One" that opens the book right above
        // "Chapter 1" shouldn't become its own one-line chapter; its context already rides along as
        // the chapter-title prefix).
        let firstStart = boundaries[0].location
        let prologue = ns.substring(to: firstStart).trimmingCharacters(in: .whitespacesAndNewlines)
        if !prologue.isEmpty, !isLoneHeadingLine(prologue) {
            chapters.append(RawChapter(title: "Front Matter", text: prologue))
        }

        for (i, b) in boundaries.enumerated() {
            let start = b.location
            let end = (i + 1 < boundaries.count) ? boundaries[i + 1].location : ns.length
            let body = ns.substring(with: NSRange(location: start, length: end - start))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                let t = b.title.isEmpty ? "Chapter \(chapters.count + 1)" : b.title
                chapters.append(RawChapter(title: t, text: body))
            }
        }
        return chapters.isEmpty ? [RawChapter(title: bookTitle, text: trimmed)] : chapters
    }

    /// True when `text` is nothing but a single heading line (so it's a stray "Part One" / "Chapter 1"
    /// label with no body) — i.e. one detected hit that spans the whole trimmed text. Used to avoid
    /// promoting a content-free part heading into its own "Front Matter" chapter.
    private static func isLoneHeadingLine(_ text: String) -> Bool {
        let hits = headingHits(in: text)
        guard hits.count == 1 else { return false }
        return hits[0].range == NSRange(location: 0, length: (text as NSString).length)
    }

    // MARK: - Title prettifiers (for headings detected in odd casing)

    /// Title-case a named section that may carry a numeral/letter ("APPENDIX b" → "Appendix B").
    private static func titleCasedNamed(_ s: String) -> String { s.capitalizedTitle }

    /// Clean a bare-number heading: keep the number, drop a lone trailing period ("12." → "12"),
    /// but preserve any "12 — Title" tail.
    private static func bareNumberTitle(_ s: String) -> String {
        var t = s
        if t.hasSuffix(".") { t.removeLast() }
        return t.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Paragraph chunking (mirrors _paragraph_chunks / _sentence_chunks)

    /// Break a chapter's `text` into chunks under `maxChars`, preferring paragraph boundaries and
    /// falling back to sentence boundaries for over-long paragraphs. Each returned chunk is one TTS
    /// call (and becomes one timed `segment`). Never returns an empty array for non-empty input —
    /// at worst it returns the trimmed whole text as a single (over-cap) chunk, matching Python's
    /// `chunks or [text]` guard.
    static func paragraphChunks(_ text: String, maxChars: Int = defaultMaxChars) -> [String] {
        let cap = max(1, maxChars)
        let paragraphs = splitParagraphs(text)
        guard !paragraphs.isEmpty else {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? [] : [t]
        }

        var chunks: [String] = []
        var current: [String] = []
        var currentLen = 0

        for para in paragraphs {
            if para.count > cap {
                // Flush what we have, then sentence-split the over-long paragraph.
                if !current.isEmpty {
                    chunks.append(current.joined(separator: "\n\n"))
                    current = []; currentLen = 0
                }
                chunks.append(contentsOf: sentenceChunks(para, maxChars: cap))
                continue
            }
            // +2 accounts for the "\n\n" join when appending to a non-empty buffer.
            let projected = currentLen + para.count + (current.isEmpty ? 0 : 2)
            if !current.isEmpty && projected > cap {
                chunks.append(current.joined(separator: "\n\n"))
                current = [para]; currentLen = para.count
            } else {
                current.append(para)
                currentLen = projected
            }
        }
        if !current.isEmpty { chunks.append(current.joined(separator: "\n\n")) }

        let cleaned = chunks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if cleaned.isEmpty {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? [] : [t]
        }
        return cleaned
    }

    /// Split an over-long paragraph on sentence boundaries (after . ! ?), packing sentences into
    /// chunks under `maxChars`. A single sentence longer than the cap is still emitted whole (TTS
    /// will accept it; we never hard-cut mid-word). Mirrors `_sentence_chunks`.
    static func sentenceChunks(_ text: String, maxChars: Int = defaultMaxChars) -> [String] {
        let cap = max(1, maxChars)
        let sentences = splitSentences(text)
        var chunks: [String] = []
        var current = ""
        for s in sentences where !s.isEmpty {
            if !current.isEmpty && current.count + s.count + 1 > cap {
                chunks.append(current)
                current = s
            } else {
                current = current.isEmpty ? s : "\(current) \(s)"
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks.isEmpty ? [text.trimmingCharacters(in: .whitespacesAndNewlines)] : chunks
    }

    // MARK: - Primitives

    /// Paragraphs = runs of text separated by a blank line (one-or-more newlines with optional
    /// whitespace), each trimmed; empties dropped. Mirrors Python `re.split(r"\n\s*\n", text)`.
    static func splitParagraphs(_ text: String) -> [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let re = try! NSRegularExpression(pattern: #"\n[ \t]*\n+"#)
        let ns = normalized as NSString
        var parts: [String] = []
        var last = 0
        for m in re.matches(in: normalized, range: NSRange(location: 0, length: ns.length)) {
            let piece = ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let t = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { parts.append(t) }
            last = m.range.location + m.range.length
        }
        let tail = ns.substring(from: last).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    /// Sentence split after sentence-final punctuation followed by whitespace. Mirrors
    /// `re.split(r"(?<=[.!?])\s+", text)`. Newlines inside a paragraph are first collapsed to
    /// spaces so a soft-wrapped sentence isn't split at the line break.
    static func splitSentences(_ text: String) -> [String] {
        let flat = collapseWhitespace(text)
        let re = try! NSRegularExpression(pattern: #"(?<=[.!?])\s+"#)
        let ns = flat as NSString
        var parts: [String] = []
        var last = 0
        for m in re.matches(in: flat, range: NSRange(location: 0, length: ns.length)) {
            let piece = ns.substring(with: NSRange(location: last, length: m.range.location - last))
            if !piece.isEmpty { parts.append(piece) }
            last = m.range.location + m.range.length
        }
        let tail = ns.substring(from: last)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    /// Collapse all runs of whitespace (incl. newlines) to single spaces and trim. Used for titles
    /// and for flattening a paragraph before sentence-splitting.
    static func collapseWhitespace(_ s: String) -> String {
        let re = try! NSRegularExpression(pattern: #"\s+"#)
        let ns = s as NSString
        let out = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length),
                                              withTemplate: " ")
        return out.trimmingCharacters(in: .whitespaces)
    }
}

private extension String {
    /// Title-case for headings caught in shouty/odd casing ("THE RIVER" → "The River"). Roman-numeral
    /// runs are kept upper ("Chapter Iv" would read wrong → "Chapter IV") so "PART IV" stays "Part IV".
    var capitalizedTitle: String {
        let romanScalars = CharacterSet(charactersIn: "IVXLCDM")
        return split(separator: " ", omittingEmptySubsequences: true).map { word -> String in
            let upper = word.uppercased()
            // Keep all-Roman tokens uppercase; otherwise capitalize first letter, lower the rest.
            if upper.unicodeScalars.allSatisfy({ romanScalars.contains($0) }) { return upper }
            return word.prefix(1).uppercased() + word.dropFirst().lowercased()
        }.joined(separator: " ")
    }
}
