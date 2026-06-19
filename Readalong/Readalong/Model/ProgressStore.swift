import Foundation

/// Persists per-book listening progress (chapter + position) plus the most-recently
/// opened book, so Readalong resumes exactly where you left off across launches —
/// including after tvOS evicts the app from the background or after a reinstall.
///
/// Stored in `UserDefaults`, which lives in the app container and survives an
/// upgrade install (re-deploying the same app), so your place is kept week to week.
enum ProgressStore {
    private static let progressKey = "bookProgress.v1"
    private static let lastBookKey = "lastBookId.v1"

    /// Backing store. A `var` only so tests can point it at a scratch suite.
    static var defaults: UserDefaults = .standard

    struct Entry: Codable, Equatable {
        var chapter: Int
        var time: Double
    }

    // MARK: read

    /// Saved progress for a specific book, if any.
    static func entry(for bookId: String) -> Entry? { allEntries()[bookId] }

    /// The id of the most-recently opened book.
    static var lastBookId: String? { defaults.string(forKey: lastBookKey) }

    /// Resolve the last-opened book against `books` and return where to resume.
    /// Returns `nil` if nothing is saved or the book is no longer in the library
    /// (e.g. it was deleted), in which case the caller falls back to a default.
    static func lastResume(in books: [Book]) -> (book: Book, chapter: Int, time: Double)? {
        guard let id = lastBookId,
              let book = books.first(where: { $0.id == id }) else { return nil }
        let e = entry(for: id) ?? Entry(chapter: 0, time: 0)
        return (book, e.chapter, e.time)
    }

    // MARK: write

    /// Record progress for a book and mark it as the last-opened.
    static func save(bookId: String, chapter: Int, time: Double) {
        var map = allEntries()
        map[bookId] = Entry(chapter: max(0, chapter), time: max(0, time))
        writeEntries(map)
        defaults.set(bookId, forKey: lastBookKey)
        // Mirror to the user's iCloud (no-op when iCloud is unavailable). Local file stays the
        // source of truth; this just makes the same progress show up on their other devices.
        Task { @MainActor in
            CloudSync.shared.pushProgress(changed: bookId)
            CloudSync.shared.pushLastBook()
        }
    }

    /// Drop a book's saved progress (e.g. when it's removed from the library).
    static func forget(bookId: String) {
        var map = allEntries()
        map.removeValue(forKey: bookId)
        writeEntries(map)
        if lastBookId == bookId { defaults.removeObject(forKey: lastBookKey) }
        Task { @MainActor in
            CloudSync.shared.pushProgress(changed: bookId)
            CloudSync.shared.pushLastBook()
        }
    }

    // MARK: storage

    private static func allEntries() -> [String: Entry] {
        guard let data = defaults.data(forKey: progressKey),
              let map = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return map
    }

    private static func writeEntries(_ map: [String: Entry]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: progressKey)
    }
}

/// Persists user bookmarks per book (chapter + position), saved to `UserDefaults`
/// alongside `ProgressStore` so they survive relaunch, background eviction, and upgrade
/// installs. Bookmarks let you mark spots and jump back/forward between them.
enum BookmarkStore {
    private static let key = "bookmarks.v1"

    /// Backing store. A `var` only so tests can point it at a scratch suite.
    static var defaults: UserDefaults = .standard

    struct Bookmark: Codable, Equatable, Identifiable {
        var chapter: Int
        var time: Double
        var id: String { "\(chapter)@\(Int((time * 1000).rounded()))" }
    }

    /// Bookmarks for a book, ordered by chapter then time.
    static func list(for bookId: String) -> [Bookmark] {
        (all()[bookId] ?? []).sorted { $0.chapter != $1.chapter ? $0.chapter < $1.chapter : $0.time < $1.time }
    }

    /// Add a bookmark, unless one already exists within `tolerance` seconds in that chapter.
    static func add(bookId: String, chapter: Int, time: Double, tolerance: Double = 1.0) {
        var map = all()
        var marks = map[bookId] ?? []
        let t = max(0, time), ch = max(0, chapter)
        guard !marks.contains(where: { $0.chapter == ch && abs($0.time - t) < tolerance }) else { return }
        marks.append(Bookmark(chapter: ch, time: t))
        map[bookId] = marks
        write(map)
        pushToCloud()
    }

    /// Remove the bookmark nearest `time` in `chapter` (within `tolerance`); no-op if none.
    static func remove(bookId: String, chapter: Int, time: Double, tolerance: Double = 1.0) {
        var map = all()
        guard var marks = map[bookId] else { return }
        guard let idx = marks.enumerated()
            .filter({ $0.element.chapter == chapter && abs($0.element.time - time) < tolerance })
            .min(by: { abs($0.element.time - time) < abs($1.element.time - time) })?.offset else { return }
        marks.remove(at: idx)
        map[bookId] = marks.isEmpty ? nil : marks
        write(map)
        pushToCloud()
    }

    /// Drop all bookmarks for a book (when it's removed from the library).
    static func forget(bookId: String) {
        var map = all()
        map.removeValue(forKey: bookId)
        write(map)
        pushToCloud()
    }

    /// Mirror bookmarks to the user's iCloud (no-op when iCloud is unavailable). Local file
    /// remains the source of truth; remote bookmarks are merged by union on the other devices.
    private static func pushToCloud() {
        Task { @MainActor in CloudSync.shared.pushBookmarks() }
    }

    private static func all() -> [String: [Bookmark]] {
        guard let data = defaults.data(forKey: key),
              let map = try? JSONDecoder().decode([String: [Bookmark]].self, from: data)
        else { return [:] }
        return map
    }
    private static func write(_ map: [String: [Bookmark]]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: key)
    }
}

/// Persists the user's playback preferences — narration speed and the skip-back/forward
/// intervals — in `UserDefaults`, so the choices made via the transport's long-press pickers
/// and Settings survive relaunch (previously these reset to 1.0× / 15s / 30s every launch).
///
/// Read once when the `AudioController` is constructed and written whenever a preference changes.
/// Kept tiny + value-typed (a `var defaults` only so tests can point at a scratch suite), matching
/// the other stores. The same keys are mirrored into the backup envelope so a Restore brings them
/// back too.
enum PlaybackPrefsStore {
    static let rateKey = "playbackRate.v1"
    static let skipBackKey = "skipBack.v1"
    static let skipForwardKey = "skipForward.v1"

    /// Backing store. A `var` only so tests can point it at a scratch suite.
    static var defaults: UserDefaults = .standard

    /// Saved narration rate, or `fallback` if none/invalid was stored.
    static func rate(default fallback: Float) -> Float {
        let v = defaults.object(forKey: rateKey) as? Double
        return v.map { Float($0) } ?? fallback
    }
    /// Saved skip-back seconds, or `fallback` if none was stored.
    static func skipBack(default fallback: Double) -> Double {
        defaults.object(forKey: skipBackKey) as? Double ?? fallback
    }
    /// Saved skip-forward seconds, or `fallback` if none was stored.
    static func skipForward(default fallback: Double) -> Double {
        defaults.object(forKey: skipForwardKey) as? Double ?? fallback
    }

    static func setRate(_ r: Float) { defaults.set(Double(r), forKey: rateKey) }
    static func setSkipBack(_ s: Double) { defaults.set(s, forKey: skipBackKey) }
    static func setSkipForward(_ s: Double) { defaults.set(s, forKey: skipForwardKey) }
}
