import Foundation

/// How the library grid is ordered. Persisted (raw value) in `UserDefaults` so the user's
/// choice survives relaunch like progress/bookmarks/cover overrides do.
///
/// - `.alpha` / `.reverseAlpha`: by title A→Z / Z→A.
/// - `.recent`: most-recently-opened first (see `RecencyStore`); books never opened fall
///   back to title order so the list is always fully determined.
/// - `.custom`: the user's hand-arranged order (see `BookOrderStore`); books not yet placed
///   append in title order.
enum LibrarySort: String, CaseIterable, Identifiable {
    case alpha, reverseAlpha, recent, custom
    var id: String { rawValue }

    /// Short, localized label for the header control. A–Z / Z–A are orthographic markers that read
    /// the same everywhere, so only the word labels carry translations.
    var label: String {
        switch self {
        case .alpha:        return "A–Z"
        case .reverseAlpha: return "Z–A"
        case .recent:       return String(localized: "Recent")
        case .custom:       return String(localized: "Custom")
        }
    }

    /// SF Symbol shown in the menu / button.
    var symbol: String {
        switch self {
        case .alpha:        return "arrow.up"
        case .reverseAlpha: return "arrow.down"
        case .recent:       return "clock"
        case .custom:       return "hand.draw"
        }
    }
}

/// Persists the chosen library sort mode. Static façade (mirrors `CoverStore`/`ProgressStore`)
/// so any view can read/write it without threading a store through the hierarchy. Posts
/// `didChange` so the library can re-sort live when the mode flips (e.g. a reorder switches it
/// to `.custom`).
enum LibrarySortStore {
    private static let key = "librarySort.v1"
    static let didChange = Notification.Name("LibrarySortStore.didChange")

    /// Backing store. A `var` only so tests can point it at a scratch suite.
    static var defaults: UserDefaults = .standard

    static var current: LibrarySort {
        get { defaults.string(forKey: key).flatMap(LibrarySort.init(rawValue:)) ?? .alpha }
        set {
            guard newValue != current else { return }
            defaults.set(newValue.rawValue, forKey: key)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }
}

/// Records when each book was last opened (`bookId → Date`), in `UserDefaults`. There is no
/// other per-book "opened" timestamp in the app, so this is the source of truth for the
/// `.recent` sort. A `var defaults` lets tests redirect storage.
enum RecencyStore {
    private static let key = "bookRecency.v1"
    static let didChange = Notification.Name("RecencyStore.didChange")

    static var defaults: UserDefaults = .standard

    /// Stamp `bookId` as opened *now*. Called from the library's open action.
    static func record(_ bookId: String) {
        var map = all()
        map[bookId] = Date()
        write(map)
    }

    /// Last-opened date for a book, or `nil` if it has never been opened.
    static func lastOpened(_ bookId: String) -> Date? { all()[bookId] }

    /// Drop a book's timestamp (when it leaves the library).
    static func forget(_ bookId: String) {
        var map = all()
        guard map.removeValue(forKey: bookId) != nil else { return }
        write(map)
    }

    private static func all() -> [String: Date] {
        guard let data = defaults.data(forKey: key),
              let map = try? JSONDecoder().decode([String: Date].self, from: data)
        else { return [:] }
        return map
    }
    private static func write(_ map: [String: Date]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}

/// Persists the user's hand-arranged custom order as an ordered array of `bookId`s in
/// `UserDefaults`. tvOS has no native drag-reorder, so reordering happens via the book card's
/// context-menu "Move" actions (`moveLeft`/`moveRight`/`moveToFront`), which mutate this list.
///
/// `apply(to:)` sorts a book list by this order; any book not yet placed (new imports) appends
/// in title order, so the grid is always fully determined even before the user arranges things.
enum BookOrderStore {
    private static let key = "bookOrder.v1"
    static let didChange = Notification.Name("BookOrderStore.didChange")

    static var defaults: UserDefaults = .standard

    /// The stored order (may reference books no longer present; those are ignored on apply).
    static func order() -> [String] {
        guard let data = defaults.data(forKey: key),
              let ids = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return ids
    }

    /// Order `books` by the stored custom order. Books absent from the stored order append in
    /// title order (stable, predictable for freshly-imported books).
    static func apply(to books: [Book]) -> [Book] {
        let stored = order()
        // Rank by FIRST occurrence, tolerating accidental duplicate ids in the stored order.
        // `Dictionary(uniqueKeysWithValues:)` traps on a duplicate key, so a corrupted/duplicated
        // order blob would crash the whole library; `uniquingKeysWith` keeps the earliest rank instead.
        let rank = Dictionary(stored.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let byTitle = books.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        // Placed books first (in stored order), then the rest by title — both already sorted, so a
        // stable partition keeps each group's order.
        return byTitle.sorted { a, b in
            switch (rank[a.id], rank[b.id]) {
            case let (ra?, rb?): return ra < rb     // both placed → stored order
            case (_?, nil):      return true        // placed before unplaced
            case (nil, _?):      return false
            case (nil, nil):     return false       // both unplaced → keep title order (stable)
            }
        }
    }

    /// Move `bookId` one slot toward the front within `currentIds` (the order as currently
    /// displayed). Persists the full resulting order so unplaced books become placed too.
    static func moveLeft(_ bookId: String, within currentIds: [String]) {
        shift(bookId, by: -1, within: currentIds)
    }
    /// Move `bookId` one slot toward the back.
    static func moveRight(_ bookId: String, within currentIds: [String]) {
        shift(bookId, by: +1, within: currentIds)
    }
    /// Move `bookId` to the very front.
    static func moveToFront(_ bookId: String, within currentIds: [String]) {
        var ids = currentIds
        guard let i = ids.firstIndex(of: bookId) else { return }
        ids.remove(at: i)
        ids.insert(bookId, at: 0)
        write(ids)
    }

    /// Forget a book's placement (when it leaves the library).
    static func forget(_ bookId: String) {
        let ids = order()
        guard ids.contains(bookId) else { return }
        write(ids.filter { $0 != bookId })
    }

    private static func shift(_ bookId: String, by delta: Int, within currentIds: [String]) {
        var ids = currentIds
        guard let i = ids.firstIndex(of: bookId) else { return }
        let j = i + delta
        guard ids.indices.contains(j) else { return }   // already at an end → no-op
        ids.swapAt(i, j)
        write(ids)
    }

    private static func write(_ ids: [String]) {
        guard let data = try? JSONEncoder().encode(ids) else { return }
        defaults.set(data, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
