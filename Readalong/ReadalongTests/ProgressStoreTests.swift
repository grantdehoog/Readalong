import XCTest
@testable import Readalong

/// Tests for `ProgressStore` — the per-book resume positions that let Readalong
/// reopen exactly where you left off. Runs against a throwaway UserDefaults suite
/// so it never touches real app state.
final class ProgressStoreTests: XCTestCase {
    private var suiteName = ""
    private var original: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ProgressStoreTests-\(UUID().uuidString)"
        original = ProgressStore.defaults
        ProgressStore.defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        ProgressStore.defaults.removePersistentDomain(forName: suiteName)
        ProgressStore.defaults = original
        super.tearDown()
    }

    func testNothingSavedReturnsNil() {
        XCTAssertNil(ProgressStore.lastBookId)
        XCTAssertNil(ProgressStore.entry(for: "eoe"))
        XCTAssertNil(ProgressStore.lastResume(in: Catalog.bundled))
    }

    func testSaveAndReadBack() {
        ProgressStore.save(bookId: "eoe", chapter: 1, time: 42.5)
        XCTAssertEqual(ProgressStore.entry(for: "eoe"), .init(chapter: 1, time: 42.5))
        XCTAssertEqual(ProgressStore.lastBookId, "eoe")
    }

    func testBooksAreIndependentAndLatestSaveWins() {
        ProgressStore.save(bookId: "eoe", chapter: 0, time: 10)
        ProgressStore.save(bookId: "moby", chapter: 0, time: 5)
        XCTAssertEqual(ProgressStore.entry(for: "eoe")?.time, 10)   // each book keeps its own spot
        XCTAssertEqual(ProgressStore.entry(for: "moby")?.time, 5)
        XCTAssertEqual(ProgressStore.lastBookId, "moby")            // most recent open is the resume target
    }

    func testLastResumeResolvesAgainstLibrary() {
        // Use a book that is actually in the bundled catalog so lastResume can resolve it.
        ProgressStore.save(bookId: "eoe", chapter: 0, time: 12)
        let r = ProgressStore.lastResume(in: Catalog.bundled)
        XCTAssertEqual(r?.book.id, "eoe")
        XCTAssertEqual(r?.chapter, 0)
        XCTAssertEqual(r?.time, 12)
    }

    func testLastResumeNilWhenBookNoLongerInLibrary() {
        ProgressStore.save(bookId: "import-deleted", chapter: 0, time: 1)
        XCTAssertNil(ProgressStore.lastResume(in: Catalog.bundled))  // deleted book → fall back to default
    }

    func testForgetClearsEntryAndLastPointer() {
        ProgressStore.save(bookId: "eoe", chapter: 2, time: 99)
        ProgressStore.forget(bookId: "eoe")
        XCTAssertNil(ProgressStore.entry(for: "eoe"))
        XCTAssertNil(ProgressStore.lastBookId)
    }

    func testForgetOneKeepsTheOther() {
        ProgressStore.save(bookId: "eoe", chapter: 0, time: 3)
        ProgressStore.save(bookId: "moby", chapter: 0, time: 7)
        ProgressStore.forget(bookId: "moby")
        XCTAssertNil(ProgressStore.entry(for: "moby"))
        XCTAssertEqual(ProgressStore.entry(for: "eoe")?.time, 3)
    }

    func testNegativeValuesClampToZero() {
        ProgressStore.save(bookId: "eoe", chapter: -3, time: -8)
        XCTAssertEqual(ProgressStore.entry(for: "eoe"), .init(chapter: 0, time: 0))
    }
}

/// Tests for `BookmarkStore` — user bookmarks persisted across launches.
final class BookmarkStoreTests: XCTestCase {
    private var suiteName = ""
    private var original: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "BookmarkStoreTests-\(UUID().uuidString)"
        original = BookmarkStore.defaults
        BookmarkStore.defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        BookmarkStore.defaults.removePersistentDomain(forName: suiteName)
        BookmarkStore.defaults = original
        super.tearDown()
    }

    func testAddListAndOrder() {
        BookmarkStore.add(bookId: "eoe", chapter: 1, time: 5)
        BookmarkStore.add(bookId: "eoe", chapter: 0, time: 30)
        let list = BookmarkStore.list(for: "eoe")
        XCTAssertEqual(list.map(\.chapter), [0, 1])      // sorted by chapter then time
        XCTAssertEqual(list.first?.time, 30)
    }

    func testDuplicateWithinToleranceIgnored() {
        BookmarkStore.add(bookId: "eoe", chapter: 0, time: 30)
        BookmarkStore.add(bookId: "eoe", chapter: 0, time: 30.4)   // within 1s → ignored
        XCTAssertEqual(BookmarkStore.list(for: "eoe").count, 1)
    }

    func testRemoveNearest() {
        BookmarkStore.add(bookId: "eoe", chapter: 0, time: 30)
        BookmarkStore.remove(bookId: "eoe", chapter: 0, time: 30.2)
        XCTAssertTrue(BookmarkStore.list(for: "eoe").isEmpty)
    }

    func testPersistsAndForget() {
        BookmarkStore.add(bookId: "eoe", chapter: 2, time: 12)
        XCTAssertEqual(BookmarkStore.list(for: "eoe").first?.time, 12)   // survives a fresh read
        BookmarkStore.forget(bookId: "eoe")
        XCTAssertTrue(BookmarkStore.list(for: "eoe").isEmpty)
    }
}
