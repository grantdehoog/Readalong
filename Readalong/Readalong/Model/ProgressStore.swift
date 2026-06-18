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
    }

    /// Drop a book's saved progress (e.g. when it's removed from the library).
    static func forget(bookId: String) {
        var map = allEntries()
        map.removeValue(forKey: bookId)
        writeEntries(map)
        if lastBookId == bookId { defaults.removeObject(forKey: lastBookKey) }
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
