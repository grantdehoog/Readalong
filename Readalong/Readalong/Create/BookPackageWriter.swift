import Foundation

/// Writes a generated book into a Readalong package folder the Library can open — directly, using
/// the documented `readalong.json` format, without going through `ImportedBooks.installFromStaging`
/// (which is for *uploaded* packages and isn't a public persist helper).
///
/// **Why v1 (per-chapter audio + sync), not v2 (combined + inline):**
/// The brief calls v1 "simplest for incremental chapter-by-chapter creation," and it is: each
/// chapter owns its own `chN.wav` + `chN.sync.json`, so generating or *re-generating* one chapter
/// rewrites only that chapter's two files + the manifest — no need to re-stitch one giant combined
/// audio every time a single chapter changes. A book is usable with only some chapters generated
/// (ungenerated chapters simply have no `audio`/`sync` yet and are skipped by the reader).
///
/// **Where it lands:** a folder under `ImportedBooks.booksDir` (Caches/Readalong/Books) named
/// `<slug>-<id>`. `LibraryStore.reload()` → `ImportedBooks.loadAll()` scans that directory for
/// folders containing `readalong.json` and builds a `Book` with id `"import-" + folderName`, so the
/// generated book appears in the Library and plays with synced highlighting exactly like an
/// imported one. We reuse a *stable* folder name per project (so regeneration updates in place
/// instead of creating duplicates).
///
/// The manifest + sync JSON shapes here are byte-compatible with what `ReadalongPackage` /
/// `SyncLoader` decode (verified against `Model/Stores.swift` + `Model/Book.swift`).
enum BookPackageWriter {

    /// A chapter ready to persist: its title, the concatenated chapter WAV, and the paragraph-level
    /// timed segments (0-based within the chapter). `nil` audio/segments means "not generated yet".
    struct PreparedChapter {
        var title: String
        var wav: Data?
        var segments: [TimedSegment]
        var duration: Double
        var isGenerated: Bool { wav != nil && !segments.isEmpty }
    }

    /// One paragraph-level timed unit (chapter-relative), matching the pipeline's `sync.json` rows.
    struct TimedSegment {
        var start: Double
        var end: Double
        var text: String
    }

    enum WriteError: LocalizedError {
        case noChapters
        case write(String)
        var errorDescription: String? {
            switch self {
            case .noChapters:    return "No chapters to write."
            case .write(let m):  return "Couldn't save the book: \(m)"
            }
        }
    }

    /// Folder for a project's package, by stable project id (so regeneration overwrites in place and
    /// the Library book keeps a stable identity). Lives under the same `booksDir` imported books use.
    static func folderURL(projectId: String, title: String) -> URL {
        let name = "gen-\(slug(title))-\(projectId.prefix(8))"
        return ImportedBooks.booksDir.appendingPathComponent(name, isDirectory: true)
    }

    /// The Library book id this package will surface as (mirrors `loadAll`'s
    /// `"import-" + folder.lastPathComponent`). Lets the UI deep-link / find the generated book.
    static func libraryBookId(projectId: String, title: String) -> String {
        "import-" + folderURL(projectId: projectId, title: title).lastPathComponent
    }

    /// Write (or rewrite) the whole package: the manifest + every *generated* chapter's `chN.wav`
    /// and its read-along sync file, plus (optionally) the cleaned full-text export. Ungenerated
    /// chapters are listed in the manifest (so titles/order are preserved and the book reads as
    /// "in progress") but carry no `audio`/`sync` refs.
    ///
    /// **Per-chapter sync filename:** each generated chapter's timing file is named
    /// `<BookSlug>_<ChapterSlug>_readalong.json` (e.g. `the-dying-detective_chapter-1_readalong.json`)
    /// — human-readable, per the brief — and the manifest's `sync` field is set to that exact name so
    /// the Library loader (which reads `sync:` verbatim) finds it. Two chapters with the same title get
    /// the index appended to keep names unique (`…_chapter_1_readalong.json`, `…_chapter_2_…`). The
    /// per-book MANIFEST itself stays named exactly `readalong.json` — `ImportedBooks.loadAll()` scans
    /// folders for that filename to discover packages, so renaming it would break discovery. Audio stays
    /// `chN.wav`.
    ///
    /// **Clean-text export:** when `cleanText` is non-nil/non-empty it's written as
    /// `<BookSlug>_clean.txt` so the Download stage can offer the repaired full text (the package's
    /// download server serves every file in the folder). Passing nil leaves any prior export untouched.
    ///
    /// Idempotent and crash-safe per chapter: each chapter's files are written atomically; a chapter
    /// that fails to encode is left out rather than corrupting the manifest. The manifest is written
    /// last, so a half-written package is never referenced. Re-generating a chapter calls this again
    /// with that chapter's new `wav`/`segments` and the rest unchanged.
    @discardableResult
    static func write(projectId: String, title: String, author: String,
                      model: String, voice: String, accentHex: UInt32 = 0x65D1FF,
                      chapters: [PreparedChapter], cleanText: String? = nil) throws -> URL {
        guard !chapters.isEmpty else { throw WriteError.noChapters }
        let fm = FileManager.default
        let folder = folderURL(projectId: projectId, title: title)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw WriteError.write(error.localizedDescription)
        }

        // Resolve every chapter's read-along sync filename once (collision-safe across the whole book),
        // so the names written to disk and recorded in the manifest always agree.
        let syncNames = syncFileNames(bookTitle: title, chapterTitles: chapters.map { $0.title })

        var manifestChapters: [ReadalongPackage.Chap] = []
        for (i, ch) in chapters.enumerated() {
            let audioName = "ch\(i).wav"
            let syncName = syncNames[i]
            let audioURL = folder.appendingPathComponent(audioName)
            let syncURL = folder.appendingPathComponent(syncName)

            if let wav = ch.wav, !ch.segments.isEmpty {
                do {
                    try wav.write(to: audioURL, options: .atomic)
                    let syncData = try encodeSync(segments: ch.segments, duration: ch.duration)
                    try syncData.write(to: syncURL, options: .atomic)
                    manifestChapters.append(ReadalongPackage.Chap(
                        title: ch.title, audio: audioName, sync: syncName,
                        start: nil, duration: nil, segments: nil))
                } catch {
                    // Don't poison the package: drop this chapter's stale/partial files and list it
                    // as not-yet-generated so a retry can re-write it cleanly.
                    try? fm.removeItem(at: audioURL)
                    try? fm.removeItem(at: syncURL)
                    manifestChapters.append(ReadalongPackage.Chap(
                        title: ch.title, audio: nil, sync: nil,
                        start: nil, duration: nil, segments: nil))
                }
            } else {
                // Not generated yet — keep the title/order, drop any prior files for this slot.
                try? fm.removeItem(at: audioURL)
                try? fm.removeItem(at: syncURL)
                manifestChapters.append(ReadalongPackage.Chap(
                    title: ch.title, audio: nil, sync: nil,
                    start: nil, duration: nil, segments: nil))
            }
        }

        // The cleaned full-text export (best-effort, additive): write it when supplied. A failure here
        // must not fail the whole package write — the audio/sync are what matter — so it's swallowed.
        if let cleanText, !cleanText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let exportURL = folder.appendingPathComponent(cleanTextFileName(bookTitle: title))
            try? Data(cleanText.utf8).write(to: exportURL, options: .atomic)
        }

        let pkg = ReadalongPackage(
            schema: "readalong/1", title: title, author: author,
            model: model, voice: voice, accent: hexString(accentHex),
            cover: nil, audio: nil, chapters: manifestChapters)

        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(pkg)
            // The manifest is ALWAYS `readalong.json` — `ImportedBooks.loadAll()` discovers packages by
            // this exact filename, so it must never be renamed (only the per-chapter sync files are).
            try data.write(to: folder.appendingPathComponent("readalong.json"), options: .atomic)
        } catch {
            throw WriteError.write(error.localizedDescription)
        }
        return folder
    }

    // MARK: - File naming (pure — unit-tested)

    /// The per-chapter read-along sync filenames for a whole book, indexed to match `chapterTitles`.
    /// Each is `<BookSlug>_<ChapterSlug>_readalong.json`; duplicate names (two chapters that slug to the
    /// same thing — e.g. identical titles, or titles that differ only in punctuation) get the 1-based
    /// chapter index appended (`…_2_readalong.json`) so every file is unique within the package. Pure +
    /// `static` so `BookGenerator.persist` can compute the SAME names when reading sibling chapters back,
    /// and so it's unit-testable. `bookSlug` is computed once and shared across chapters.
    static func syncFileNames(bookTitle: String, chapterTitles: [String]) -> [String] {
        let bookSlug = slug(bookTitle)
        var used = Set<String>()
        return chapterTitles.enumerated().map { i, chapTitle in
            let base = "\(bookSlug)_\(slug(chapTitle))_readalong.json"
            // Unique base → use it; a collision → disambiguate with the 1-based chapter index.
            if used.insert(base).inserted { return base }
            let indexed = "\(bookSlug)_\(slug(chapTitle))_\(i + 1)_readalong.json"
            used.insert(indexed)
            return indexed
        }
    }

    /// The downloadable clean-text export filename for a book: `<BookSlug>_clean.txt`.
    static func cleanTextFileName(bookTitle: String) -> String { "\(slug(bookTitle))_clean.txt" }

    /// Encode a chapter's segments to the `sync.json` shape `SyncLoader.fromURL` decodes:
    /// `{ "duration": <s>, "segments": [ { "start","end","text" }, … ] }`. Times are chapter-relative
    /// and rounded to 3 dp (matching the Python pipeline's `package.py`).
    static func encodeSync(segments: [TimedSegment], duration: Double) throws -> Data {
        let rows: [[String: Any]] = segments.map {
            ["start": round3($0.start), "end": round3($0.end), "text": $0.text]
        }
        let obj: [String: Any] = ["duration": round3(duration), "segments": rows]
        return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])
    }

    /// Remove a project's whole package folder (e.g. the user deletes the in-progress book before
    /// it's worth keeping). Safe if it doesn't exist.
    static func removePackage(projectId: String, title: String) {
        try? FileManager.default.removeItem(at: folderURL(projectId: projectId, title: title))
    }

    // MARK: helpers

    /// Folder-name slug — letters/numbers kept, everything else collapsed to single dashes, capped.
    /// (Matches the spirit of `ImportedBooks.slug` but trims doubled/edge dashes for a tidy name.)
    static func slug(_ s: String) -> String {
        let mapped = s.lowercased().map { ($0.isLetter || $0.isNumber) ? $0 : "-" }
        var out = String(mapped)
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let capped = String(out.prefix(24))
        return capped.isEmpty ? "book" : capped
    }

    private static func hexString(_ hex: UInt32) -> String {
        String(format: "#%06X", hex & 0xFFFFFF)
    }
    private static func round3(_ v: Double) -> Double {
        (v * 1000).rounded() / 1000
    }
}
