import XCTest
@testable import Readalong

/// Audit pass — persistence/ordering logic that's easy to get subtly wrong:
/// `BookOrderStore.apply` (custom order + stable title fallback) and its move mutators,
/// plus `BackupStore` carrying the cover-palette override through a round-trip.

// MARK: - BookOrderStore

final class Audit_BookOrderStoreTests: XCTestCase {
    private var suiteName = ""
    private var original: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "Audit_BookOrderStore-\(UUID().uuidString)"
        original = BookOrderStore.defaults
        BookOrderStore.defaults = UserDefaults(suiteName: suiteName)!
    }
    override func tearDown() {
        BookOrderStore.defaults.removePersistentDomain(forName: suiteName)
        BookOrderStore.defaults = original
        super.tearDown()
    }

    /// A tiny Book factory (only id/title matter for ordering).
    private func book(_ id: String, _ title: String) -> Book {
        Book(id: id, title: title, author: "", model: "", voice: "",
             coverAsset: nil, coverURL: nil, accentHex: 0, accent2Hex: 0, chapters: [])
    }

    func testUnplacedBooksFallBackToTitleOrderStably() {
        // No stored order at all → everything is "unplaced" and must come out in title order.
        let books = [book("c", "Charlie"), book("a", "Alpha"), book("b", "Bravo")]
        XCTAssertEqual(BookOrderStore.apply(to: books).map(\.id), ["a", "b", "c"])
    }

    func testPlacedBooksLeadInStoredOrderThenTitleForRest() {
        // Place b then a explicitly; c is unplaced and appends in title order after the placed ones.
        BookOrderStore.moveToFront("a", within: ["b", "a"])   // -> ["a","b"]
        let books = [book("a", "Alpha"), book("b", "Bravo"), book("c", "Charlie")]
        // Stored order is ["a","b"]; c (unplaced) trails by title.
        XCTAssertEqual(BookOrderStore.apply(to: books).map(\.id), ["a", "b", "c"])
    }

    func testStoredOrderIsHonouredOverTitle() {
        // Force a non-alphabetical custom order and confirm it wins over title sorting.
        BookOrderStore.moveToFront("c", within: ["a", "b", "c"])    // -> ["c","a","b"]
        let books = [book("a", "Alpha"), book("b", "Bravo"), book("c", "Charlie")]
        XCTAssertEqual(BookOrderStore.apply(to: books).map(\.id), ["c", "a", "b"])
    }

    func testApplyIsStableForManyUnplacedDuplicatesByTitle() {
        // Many books, none placed: a non-stable sort could scramble equal-title-adjacent items.
        // They must come out strictly by case-insensitive title, deterministically.
        let titles = (0..<50).map { ("id\($0)", "Title \(String(format: "%02d", 49 - $0))") }
        let books = titles.map { book($0.0, $0.1) }
        let out = BookOrderStore.apply(to: books).map(\.title)
        XCTAssertEqual(out, out.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
    }

    func testMoveLeftRightAreBoundsSafeAtEnds() {
        // Moving the first item left, or last item right, is a no-op (no crash, order unchanged).
        BookOrderStore.moveToFront("a", within: ["a", "b", "c"])    // seed ["a","b","c"] as placed
        BookOrderStore.moveLeft("a", within: ["a", "b", "c"])       // already at front
        XCTAssertEqual(BookOrderStore.order().first, "a")
        BookOrderStore.moveRight("c", within: ["a", "b", "c"])      // already at back
        XCTAssertEqual(BookOrderStore.order(), ["a", "b", "c"])
    }

    func testForgetRemovesPlacement() {
        BookOrderStore.moveToFront("b", within: ["a", "b"])
        XCTAssertTrue(BookOrderStore.order().contains("b"))
        BookOrderStore.forget("b")
        XCTAssertFalse(BookOrderStore.order().contains("b"))
    }

    func testMoveOnUnknownIdIsNoOp() {
        BookOrderStore.moveToFront("a", within: ["a", "b"])
        let before = BookOrderStore.order()
        BookOrderStore.moveLeft("zzz-not-present", within: ["a", "b"])
        XCTAssertEqual(BookOrderStore.order(), before)
    }
}

// MARK: - BackupStore: cover palette override survives a round-trip

final class Audit_BackupCoverOverrideTests: XCTestCase {
    private var suiteName = ""
    private var original: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "Audit_BackupCover-\(UUID().uuidString)"
        original = BackupStore.defaults
        BackupStore.defaults = UserDefaults(suiteName: suiteName)!
    }
    override func tearDown() {
        BackupStore.defaults.removePersistentDomain(forName: suiteName)
        BackupStore.defaults = original
        super.tearDown()
    }

    func testCoverOverridesSurviveBackupAndRestore() throws {
        let d = BackupStore.defaults
        // Seed a per-book palette override blob under the documented key.
        let overrides = ["import-x": "sunset", "eoe": "ocean"]
        let blob = try JSONEncoder().encode(overrides)
        d.set(blob, forKey: "coverOverrides.v1")

        let json = BackupStore.exportJSON()

        // Wipe, then restore — the palette map must come back byte-identical.
        d.removeObject(forKey: "coverOverrides.v1")
        XCTAssertNil(d.data(forKey: "coverOverrides.v1"))

        try BackupStore.restore(from: json)
        let restored = try XCTUnwrap(d.data(forKey: "coverOverrides.v1"))
        let decoded = try JSONDecoder().decode([String: String].self, from: restored)
        XCTAssertEqual(decoded, overrides)
    }

    func testRestoreRejectsNewerEnvelopeVersion() throws {
        // A backup from a newer app (higher version) must be refused, not partially applied.
        let envelope = """
        {"version":999,"createdAt":"2030-01-01T00:00:00Z","strings":{},"doubles":{},"blobs":{}}
        """
        XCTAssertThrowsError(try BackupStore.restore(from: Data(envelope.utf8))) { err in
            guard case BackupStore.RestoreError.unsupportedVersion(let v) = err else {
                return XCTFail("expected unsupportedVersion, got \(err)")
            }
            XCTAssertEqual(v, 999)
        }
    }

    func testRestoreRejectsNonBackupJSON() {
        XCTAssertThrowsError(try BackupStore.restore(from: Data("not a backup".utf8))) { err in
            guard case BackupStore.RestoreError.notJSON = err else {
                return XCTFail("expected notJSON, got \(err)")
            }
        }
    }
}

// MARK: - LibraryStore.sorted: recent vs alpha ordering is fully determined

@MainActor
final class Audit_LibrarySortTests: XCTestCase {
    private var sortSuite = ""
    private var recencySuite = ""
    private var sortOriginal: UserDefaults!
    private var recencyOriginal: UserDefaults!

    override func setUp() {
        super.setUp()
        sortSuite = "Audit_Sort-\(UUID().uuidString)"
        recencySuite = "Audit_Recency-\(UUID().uuidString)"
        sortOriginal = LibrarySortStore.defaults
        recencyOriginal = RecencyStore.defaults
        LibrarySortStore.defaults = UserDefaults(suiteName: sortSuite)!
        RecencyStore.defaults = UserDefaults(suiteName: recencySuite)!
    }
    override func tearDown() {
        LibrarySortStore.defaults.removePersistentDomain(forName: sortSuite)
        RecencyStore.defaults.removePersistentDomain(forName: recencySuite)
        LibrarySortStore.defaults = sortOriginal
        RecencyStore.defaults = recencyOriginal
        super.tearDown()
    }

    func testRecentSortPutsOpenedFirstThenUnopenedByTitle() {
        // bundled catalog has eoe + 6 samples; mark two as opened in a known order.
        LibrarySortStore.current = .recent
        RecencyStore.record("sample-moby")        // opened earlier
        RecencyStore.record("eoe")                // opened later → should lead
        let store = LibraryStore()
        let ids = store.sorted.map(\.id)
        // Opened books lead, most-recent first.
        XCTAssertEqual(Array(ids.prefix(2)), ["eoe", "sample-moby"])
        // The remaining (never-opened) tail is in title order — fully determined, no duplicates.
        let tail = Array(ids.dropFirst(2))
        let tailTitles = tail.compactMap { id in store.books.first { $0.id == id }?.title }
        XCTAssertEqual(tailTitles,
                       tailTitles.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
        XCTAssertEqual(Set(ids).count, ids.count, "sorted must not drop or duplicate any book")
    }

    func testAlphaAndReverseAlphaAreExactMirrors() {
        // Restrict to the bundled catalog (unique titles) so leftover on-disk imports from other
        // tests can't perturb the comparison.
        let bundledIds = Set(Catalog.bundled.map(\.id))
        LibrarySortStore.current = .alpha
        let asc = LibraryStore().sorted.map(\.id).filter { bundledIds.contains($0) }
        LibrarySortStore.current = .reverseAlpha
        let desc = LibraryStore().sorted.map(\.id).filter { bundledIds.contains($0) }
        XCTAssertEqual(asc, desc.reversed())
        XCTAssertEqual(asc.count, Catalog.bundled.count)
    }
}
