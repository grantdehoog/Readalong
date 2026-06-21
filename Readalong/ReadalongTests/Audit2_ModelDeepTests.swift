import XCTest
@testable import Readalong

/// Audit pass 2 — persistence / model layer, deeper edges. Covers:
///   * `BookOrderStore.apply` tolerating a DUPLICATE-id order blob (it used to trap on
///     `Dictionary(uniqueKeysWithValues:)`, crashing the whole library) — the fix is locked here.
///   * `Keychain` set/get/delete round-trips, including the overwrite path that must persist the
///     newest value (the delete-then-add → update-on-duplicate fallback).
///   * `BookPackageWriter` filename generation (collision-safe) + a full v1 round-trip through the
///     same decode the Library uses, including ungenerated-chapter handling.
///   * `ProgressStore` / `BookmarkStore` / `CoverStore` round-trips + dedupe.
///   * `Book` / `BookProject` Codable backward-compat (older blobs missing newer fields still decode).
///
/// Every UserDefaults-backed store is pointed at a throwaway suite and the project store / package
/// folders are removed in teardown, so nothing leaks into the device defaults or the real Caches.

// MARK: - BookOrderStore: duplicate-id order must not crash apply()

final class Audit2_BookOrderDuplicateTests: XCTestCase {
    private var suiteName = ""
    private var original: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "Audit2_BookOrderDup-\(UUID().uuidString)"
        original = BookOrderStore.defaults
        BookOrderStore.defaults = UserDefaults(suiteName: suiteName)!
    }
    override func tearDown() {
        BookOrderStore.defaults.removePersistentDomain(forName: suiteName)
        BookOrderStore.defaults = original
        super.tearDown()
    }

    private func book(_ id: String, _ title: String) -> Book {
        Book(id: id, title: title, author: "", model: "", voice: "",
             coverAsset: nil, coverURL: nil, accentHex: 0, accent2Hex: 0, chapters: [])
    }

    func testApplyToleratesDuplicateIdsInStoredOrder() throws {
        // Seed a CORRUPTED order blob with a duplicate id directly under the documented key. Before the
        // fix this made `apply` build a dictionary from non-unique keys → runtime trap (library crash).
        let corrupted = ["b", "a", "b"]    // "b" appears twice
        BookOrderStore.defaults.set(try JSONEncoder().encode(corrupted), forKey: "bookOrder.v1")

        let books = [book("a", "Alpha"), book("b", "Bravo"), book("c", "Charlie")]
        // Must NOT crash, and the duplicate's FIRST rank wins ("b" before "a"); "c" (unplaced) trails.
        let out = BookOrderStore.apply(to: books).map(\.id)
        XCTAssertEqual(out, ["b", "a", "c"])
        XCTAssertEqual(Set(out).count, out.count, "no book dropped or duplicated by apply")
    }

    func testApplyWithEmptyOrderIsTitleSorted() {
        let books = [book("c", "Charlie"), book("a", "Alpha"), book("b", "Bravo")]
        XCTAssertEqual(BookOrderStore.apply(to: books).map(\.id), ["a", "b", "c"])
    }
}

// MARK: - Keychain round-trips (set/get/delete + overwrite persists newest)

final class Audit2_KeychainRoundTripTests: XCTestCase {
    // A unique, test-only account so we never touch the app's real API-key item.
    private var account = ""

    /// The unit-test host (an unsigned simulator bundle) has no keychain entitlement, so `SecItem*`
    /// calls fail there. Probe once and SKIP the round-trip tests when the keychain is unavailable, so
    /// they still run for real on a signed device/host but don't red-flag this environment. (The
    /// `Keychain.set` fix — errSecDuplicateItem → update — is exercised wherever the keychain works.)
    private static let keychainAvailable: Bool = {
        let probe = "audit2.probe.\(UUID().uuidString)"
        defer { Keychain.delete(account: probe) }
        return Keychain.set("probe", account: probe) && Keychain.get(account: probe) == "probe"
    }()

    override func setUp() {
        super.setUp()
        account = "audit2.test.\(UUID().uuidString)"
        Keychain.delete(account: account)   // start clean
    }
    override func tearDown() {
        Keychain.delete(account: account)   // never leave a dummy secret behind
        super.tearDown()
    }

    func testSetThenGetReturnsValue() throws {
        try XCTSkipUnless(Self.keychainAvailable, "Keychain unavailable in this (unsigned) test host")
        XCTAssertTrue(Keychain.set("first-value", account: account))
        XCTAssertEqual(Keychain.get(account: account), "first-value")
    }

    func testOverwritePersistsNewestValue() throws {
        try XCTSkipUnless(Self.keychainAvailable, "Keychain unavailable in this (unsigned) test host")
        // The delete-then-add (with update-on-duplicate fallback) must leave the LATEST value stored,
        // never silently keep the old one or drop the write.
        XCTAssertTrue(Keychain.set("old", account: account))
        XCTAssertTrue(Keychain.set("new", account: account))
        XCTAssertEqual(Keychain.get(account: account), "new")
    }

    func testDeleteRemovesValueAndIsIdempotent() throws {
        try XCTSkipUnless(Self.keychainAvailable, "Keychain unavailable in this (unsigned) test host")
        XCTAssertTrue(Keychain.set("doomed", account: account))
        XCTAssertTrue(Keychain.delete(account: account))
        XCTAssertNil(Keychain.get(account: account))
        // Deleting a missing item still "succeeds" (errSecItemNotFound treated as success).
        XCTAssertTrue(Keychain.delete(account: account))
    }

    func testGetForUnknownAccountIsNil() {
        XCTAssertNil(Keychain.get(account: "audit2.never.set.\(UUID().uuidString)"))
    }

    func testDistinctAccountsDoNotCollide() throws {
        try XCTSkipUnless(Self.keychainAvailable, "Keychain unavailable in this (unsigned) test host")
        let other = "audit2.test.other.\(UUID().uuidString)"
        defer { Keychain.delete(account: other) }
        XCTAssertTrue(Keychain.set("A", account: account))
        XCTAssertTrue(Keychain.set("B", account: other))
        XCTAssertEqual(Keychain.get(account: account), "A")
        XCTAssertEqual(Keychain.get(account: other), "B")
    }
}

// MARK: - BookPackageWriter: collision-safe filenames + v1 round-trip

final class Audit2_PackageWriterTests: ReadalongTestCase {

    func testSyncFileNamesAreUniqueEvenForDuplicateTitles() {
        let names = BookPackageWriter.syncFileNames(
            bookTitle: "My Book",
            chapterTitles: ["Chapter 1", "Chapter 1", "Chapter 1"])   // all slug to the same base
        XCTAssertEqual(Set(names).count, 3, "duplicate chapter titles still produce unique sync names")
        XCTAssertTrue(names.allSatisfy { $0.hasSuffix("_readalong.json") })
    }

    func testSyncFileNameUsesBookAndChapterSlug() {
        let names = BookPackageWriter.syncFileNames(bookTitle: "The Dying Detective",
                                                    chapterTitles: ["Chapter 1"])
        XCTAssertEqual(names[0], "the-dying-detective_chapter-1_readalong.json")
    }

    func testSlugIsFilesystemFriendlyAndNeverEmpty() {
        XCTAssertEqual(BookPackageWriter.slug("Hello, World!"), "hello-world")
        XCTAssertEqual(BookPackageWriter.slug("  ---  "), "book", "an all-punctuation title falls back to 'book'")
        XCTAssertFalse(BookPackageWriter.slug("A Very Long Title That Exceeds The Cap By A Lot").contains(" "))
    }

    func testWritePackageRoundTripsWithUngeneratedChapter() throws {
        let projectId = "audit2-pkg-\(UUID().uuidString.prefix(8))"
        let title = "Audit2 Package"
        defer { BookPackageWriter.removePackage(projectId: projectId, title: title) }

        let wav = WAVTestKit.wav(frames: 12_000)   // 0.5s
        let segs = [BookPackageWriter.TimedSegment(start: 0, end: 0.5, text: "Hello there.")]
        let chapters = [
            BookPackageWriter.PreparedChapter(title: "Chapter 1", wav: wav, segments: segs, duration: 0.5),
            // Second chapter not generated → listed but no audio/sync.
            BookPackageWriter.PreparedChapter(title: "Chapter 2", wav: nil, segments: [], duration: 0),
        ]
        let folder = try BookPackageWriter.write(
            projectId: projectId, title: title, author: "A",
            model: "Test Model", voice: "Test Voice", chapters: chapters)
        track(Book(id: "import-" + folder.lastPathComponent, title: title, author: "A", model: "", voice: "",
                   coverAsset: nil, coverURL: nil, accentHex: 0, accent2Hex: 0, chapters: []))

        // Decode the manifest with the SAME type the Library uses.
        let manifest = try Data(contentsOf: folder.appendingPathComponent("readalong.json"))
        let pkg = try JSONDecoder().decode(ReadalongPackage.self, from: manifest)
        XCTAssertEqual(pkg.chapters.count, 2)
        // Chapter 1 has refs; chapter 2 is listed but empty.
        XCTAssertEqual(pkg.chapters[0].audio, "ch0.wav")
        XCTAssertNotNil(pkg.chapters[0].sync)
        XCTAssertNil(pkg.chapters[1].audio)
        XCTAssertNil(pkg.chapters[1].sync)

        // The generated chapter's sync file decodes to the segment we wrote.
        let syncURL = folder.appendingPathComponent(pkg.chapters[0].sync!)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: syncURL)) as? [String: Any])
        XCTAssertEqual((obj["segments"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(obj["duration"] as? Double ?? 0, 0.5, accuracy: 1e-3)
    }

    func testWriteThrowsForNoChapters() {
        XCTAssertThrowsError(try BookPackageWriter.write(
            projectId: "x", title: "X", author: "A", model: "", voice: "", chapters: []))
    }

    func testLibraryBookIdMatchesFolder() {
        let id = BookPackageWriter.libraryBookId(projectId: "abc12345", title: "T")
        let folder = BookPackageWriter.folderURL(projectId: "abc12345", title: "T")
        XCTAssertEqual(id, "import-" + folder.lastPathComponent)
    }
}

// MARK: - ProgressStore / BookmarkStore round-trips

final class Audit2_ProgressBookmarkTests: XCTestCase {
    private var progSuite = ""
    private var bmSuite = ""
    private var progOriginal: UserDefaults!
    private var bmOriginal: UserDefaults!

    override func setUp() {
        super.setUp()
        progSuite = "Audit2_Prog-\(UUID().uuidString)"
        bmSuite = "Audit2_BM-\(UUID().uuidString)"
        progOriginal = ProgressStore.defaults
        bmOriginal = BookmarkStore.defaults
        ProgressStore.defaults = UserDefaults(suiteName: progSuite)!
        BookmarkStore.defaults = UserDefaults(suiteName: bmSuite)!
    }
    override func tearDown() {
        ProgressStore.defaults.removePersistentDomain(forName: progSuite)
        BookmarkStore.defaults.removePersistentDomain(forName: bmSuite)
        ProgressStore.defaults = progOriginal
        BookmarkStore.defaults = bmOriginal
        super.tearDown()
    }

    func testProgressSaveClampsNegativeAndRoundTrips() {
        ProgressStore.save(bookId: "b1", chapter: -3, time: -10)
        let e = ProgressStore.entry(for: "b1")
        XCTAssertEqual(e?.chapter, 0, "negative chapter clamps to 0")
        XCTAssertEqual(e?.time, 0, "negative time clamps to 0")
        XCTAssertEqual(ProgressStore.lastBookId, "b1")
    }

    func testForgetRemovesProgressAndLastBook() {
        ProgressStore.save(bookId: "b2", chapter: 1, time: 5)
        ProgressStore.forget(bookId: "b2")
        XCTAssertNil(ProgressStore.entry(for: "b2"))
        XCTAssertNil(ProgressStore.lastBookId, "forgetting the last-opened book clears lastBookId")
    }

    func testBookmarkDedupeWithinTolerance() {
        BookmarkStore.add(bookId: "b", chapter: 1, time: 10.0)
        BookmarkStore.add(bookId: "b", chapter: 1, time: 10.4)   // within 1s → dropped
        BookmarkStore.add(bookId: "b", chapter: 1, time: 12.0)   // far enough → kept
        let marks = BookmarkStore.list(for: "b")
        XCTAssertEqual(marks.count, 2)
        // Sorted by chapter then time.
        XCTAssertEqual(marks.map(\.time), [10.0, 12.0])
    }

    func testBookmarkRemoveNearest() {
        BookmarkStore.add(bookId: "b", chapter: 0, time: 5.0)
        BookmarkStore.add(bookId: "b", chapter: 0, time: 30.0)
        BookmarkStore.remove(bookId: "b", chapter: 0, time: 5.2)   // nearest to 5.0
        XCTAssertEqual(BookmarkStore.list(for: "b").map(\.time), [30.0])
    }

    func testBookmarkStableIdEncodesChapterAndTime() {
        let m = BookmarkStore.Bookmark(chapter: 2, time: 3.5)
        XCTAssertEqual(m.id, "2@3500")
    }
}

// MARK: - CoverStore palette round-trip

final class Audit2_CoverStoreTests: XCTestCase {
    private var suite = ""
    private var original: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "Audit2_Cover-\(UUID().uuidString)"
        original = CoverStore.defaults
        CoverStore.defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() {
        CoverStore.defaults.removePersistentDomain(forName: suite)
        CoverStore.defaults = original
        super.tearDown()
    }

    func testPaletteOverrideRoundTrips() {
        let sunset = try! XCTUnwrap(CoverPalette.preset(id: "sunset"))
        CoverStore.set(sunset, for: "book-1")
        XCTAssertEqual(CoverStore.override(for: "book-1")?.id, "sunset")
        XCTAssertNil(CoverStore.override(for: "book-2"), "unset book has no override")
    }

    func testClearRemovesPaletteOverride() {
        let ocean = try! XCTUnwrap(CoverPalette.preset(id: "ocean"))
        CoverStore.set(ocean, for: "book-1")
        CoverStore.clear(for: "book-1")
        XCTAssertNil(CoverStore.override(for: "book-1"))
    }

    func testUnknownPaletteIdResolvesNil() {
        // A stored id that's not a known preset must resolve to nil, not crash.
        CoverStore.defaults.set(try! JSONEncoder().encode(["book-1": "not-a-real-palette"]),
                                forKey: "coverOverrides.v1")
        XCTAssertNil(CoverStore.override(for: "book-1"))
    }
}

// MARK: - Book / BookProject Codable backward-compat

final class Audit2_CodableMigrationTests: XCTestCase {

    func testBookProjectDecodesWithoutNewerOptionalFields() throws {
        // A project blob from before `currentVoiceId` / `cleanText` / per-chapter `voiceId` existed.
        let json = """
        {
          "id": "p1", "title": "Old Project", "author": "A",
          "voiceId": "voice-a",
          "chapters": [
            {"id":"c1","title":"Chapter 1","text":"Body.","status":"done","duration":3.0,"chunkCount":2}
          ],
          "createdAt": 700000000,
          "modelLabel": "Qwen3-TTS Flash (cloud)"
        }
        """
        let p = try JSONDecoder().decode(BookProject.self, from: Data(json.utf8))
        XCTAssertEqual(p.id, "p1")
        XCTAssertNil(p.cleanText, "missing cleanText decodes as nil")
        XCTAssertEqual(p.chapters.count, 1)
        XCTAssertNil(p.chapters[0].voiceId, "missing per-chapter voiceId decodes as nil")
        // effectiveVoiceId falls back to the creation voice when currentVoiceId is absent.
        XCTAssertEqual(p.effectiveVoiceId, "voice-a")
    }

    func testBookProjectRoundTripsAllFields() throws {
        let original = BookProject(
            id: "p2", title: "New Project", author: "B",
            voiceId: "v1", currentVoiceId: "v2",
            chapters: [ProjectChapter(title: "Chapter 1", text: "T", status: .failed,
                                      duration: 1.0, chunkCount: 1, voiceId: "v3")],
            modelLabel: "Local", createdAt: Date(timeIntervalSince1970: 1_000_000),
            cleanText: "clean body")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(BookProject.self, from: data)
        XCTAssertEqual(decoded.currentVoiceId, "v2")
        XCTAssertEqual(decoded.cleanText, "clean body")
        XCTAssertEqual(decoded.chapters[0].voiceId, "v3")
        XCTAssertEqual(decoded.chapters[0].status, .failed)
        XCTAssertEqual(decoded.effectiveVoiceId, "v2", "effective voice is the current voice when set")
    }

    func testProjectDerivedCountsAreConsistent() {
        let chapters = [
            ProjectChapter(title: "1", text: "aaa", status: .done),
            ProjectChapter(title: "2", text: "bb", status: .failed),
            ProjectChapter(title: "3", text: "c", status: .pending),
        ]
        let p = BookProject(title: "T", author: "A", chapters: chapters)
        XCTAssertEqual(p.totalChars, 6)
        XCTAssertEqual(p.generatedCount, 1)
        XCTAssertFalse(p.allGenerated)
        XCTAssertTrue(p.anyGenerated)
        XCTAssertEqual(p.pendingChapters.count, 2, "failed + pending are both 'to do'")
        XCTAssertEqual(p.nextChapterToGenerate?.title, "2", "first non-done chapter is offered next")
    }

    func testAllGeneratedFalseForEmptyChapterList() {
        let p = BookProject(title: "Empty", author: "A", chapters: [])
        XCTAssertFalse(p.allGenerated, "a book with no chapters is not 'all generated'")
        XCTAssertNil(p.nextChapterToGenerate)
    }
}

// MARK: - Small WAV builder shared by the package round-trip test

private enum WAVTestKit {
    /// A valid 24kHz/16-bit/mono WAV of `frames` silent samples.
    static func wav(frames: Int, sampleRate: UInt32 = 24_000) -> Data {
        let channels: UInt16 = 1, bits: UInt16 = 16
        let blockAlign = Int(channels) * Int(bits) / 8
        let pcm = Data(count: frames * blockAlign)
        let byteRate = sampleRate * UInt32(channels) * UInt32(bits / 8)
        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: Array(s.utf8)) }
        func le32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        ascii("RIFF"); le32(36 + UInt32(pcm.count)); ascii("WAVE")
        ascii("fmt "); le32(16); le16(1); le16(channels); le32(sampleRate); le32(byteRate)
        le16(UInt16(blockAlign)); le16(bits)
        ascii("data"); le32(UInt32(pcm.count))
        d.append(pcm)
        return d
    }
}
