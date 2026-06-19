import Foundation

/// Mirrors the user's **listening progress + bookmarks** across their own devices (iPhone,
/// multiple Apple TVs) through `NSUbiquitousKeyValueStore` — Apple's free, per-iCloud-account
/// key-value store. On brand: the data rides the user's *own* iCloud, never our servers.
///
/// Decoupled from `ProgressStore` / `BookmarkStore` the same way `BackupStore` is: it reads
/// and writes the KNOWN local `UserDefaults` keys directly. The stores just call `push…()`
/// after they persist, so the local file remains the source of truth and stays byte-compatible
/// with Backup/Restore (we never change `Entry` / `Bookmark` on disk).
///
/// Merge policy (remote → local):
///   • progress  — last-write-wins per book, keyed on a parallel timestamp map; ties and
///                 missing timestamps fall back to "larger `time`/further chapter wins".
///   • bookmarks — union per book (bookmarks are only ever added/removed by the user; a union
///                 is the safe, non-destructive merge across devices).
///   • lastBook  — last-write-wins on a single timestamp.
///
/// SAFE WITHOUT iCLOUD — and SILENT: without the iCloud Key-Value-storage entitlement, touching
/// `NSUbiquitousKeyValueStore.default` logs noisy errors on a real device ("Unable to find
/// entitlement for KVS store", "BUG IN CLIENT OF KVS") and `synchronize()` can misbehave. So we
/// treat the KVS store as **optional** and only ever touch it when iCloud is genuinely available
/// (an iCloud account is present: `FileManager.default.ubiquityIdentityToken != nil`). When it
/// isn't, every method is a true no-op — no `.default` access, no `synchronize()`, no observer —
/// and the app behaves EXACTLY as today, just without the console errors.
///
/// To enable: add the iCloud > Key-Value storage capability in Xcode (adds the
/// `com.apple.developer.ubiquity-kvstore-identifier` entitlement). Once that's present AND the user
/// is signed into iCloud, `kvs` becomes non-nil and sync lights up — no other code change needed.
@MainActor
final class CloudSync {
    static let shared = CloudSync()

    // Local UserDefaults keys (must match ProgressStore / BookmarkStore exactly).
    private let progressKey = "bookProgress.v1"
    private let bookmarksKey = "bookmarks.v1"
    private let lastBookKey = "lastBookId.v1"

    // iCloud KVS keys (namespaced so they never collide with anything else in the store).
    private let kvsProgressKey = "cloud.bookProgress.v1"
    private let kvsProgressStampsKey = "cloud.bookProgressStamps.v1"   // [bookId: epochSeconds] for LWW
    private let kvsBookmarksKey = "cloud.bookmarks.v1"
    private let kvsLastBookKey = "cloud.lastBookId.v1"
    private let kvsLastBookStampKey = "cloud.lastBookId.stamp.v1"

    // Local mirrors of the timestamps (so we know when THIS device last wrote each record and
    // can compare against the remote stamp for last-write-wins). CloudSync-private; never read
    // by Backup/Restore.
    private let localProgressStampsKey = "cloud.local.bookProgressStamps.v1"
    private let localLastBookStampKey = "cloud.local.lastBookId.stamp.v1"

    /// Backing local store (a `var` only so tests can point it at a scratch suite).
    var defaults: UserDefaults = .standard

    /// The user's iCloud key-value store, or **nil when iCloud isn't available** (no entitlement /
    /// not signed in). nil means every sync method below short-circuits to a no-op — crucially we
    /// never even read `NSUbiquitousKeyValueStore.default`, which is what logs the KVS entitlement
    /// errors on device. Resolved once, lazily, the first time it's needed.
    private lazy var kvs: NSUbiquitousKeyValueStore? = Self.makeStoreIfAvailable()

    /// Build the KVS handle only when iCloud is genuinely usable: an iCloud account is present
    /// (`ubiquityIdentityToken != nil`). Without it, return nil so we stay completely off the KVS
    /// APIs. (Once the entitlement is added AND the user is signed in, this returns the store and
    /// sync activates with no further changes.)
    private static func makeStoreIfAvailable() -> NSUbiquitousKeyValueStore? {
        guard FileManager.default.ubiquityIdentityToken != nil else { return nil }
        return NSUbiquitousKeyValueStore.default
    }

    /// True once `start()` ran, so push calls before launch wiring are simply ignored.
    private var started = false

    private init() {}

    // MARK: - Mirror shapes (decode the SAME JSON the local stores write)

    private struct ProgressEntry: Codable {
        var chapter: Int
        var time: Double
    }
    private struct Bookmark: Codable, Hashable {
        var chapter: Int
        var time: Double
    }

    // MARK: - Lifecycle

    /// Begin syncing: pull+merge whatever iCloud already has, then watch for external changes
    /// (edits made on the user's other devices). Call once at launch. No-op effects if iCloud
    /// is unavailable — the merge just sees an empty remote.
    func start() {
        guard !started else { return }
        // No iCloud (no entitlement / not signed in) → do absolutely nothing: no observer, no
        // synchronize, no merge/seed. This is the path that keeps the console clean on device.
        guard let kvs else { return }
        started = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(externalChange(_:)),
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: kvs)
        kvs.synchronize()        // ask iCloud to surface the latest
        mergeFromCloud()         // remote → local
        pushAll()                // seed the cloud with anything local-only (first run / new device)
    }

    /// iCloud told us another device changed something — merge it in and let the app refresh.
    @objc private func externalChange(_ note: Notification) {
        mergeFromCloud()
        // Tell the UI to re-read (same signal Restore uses) so a change from another device
        // shows up without a relaunch.
        NotificationCenter.default.post(name: .readalongDataRestored, object: nil)
    }

    // MARK: - Push (local → cloud), called by the stores after they persist

    /// Mirror the current local progress map (+ a fresh timestamp for `bookId`) to iCloud.
    func pushProgress(changed bookId: String? = nil) {
        guard started, let kvs else { return }
        if let data = defaults.data(forKey: progressKey) {
            kvs.set(data, forKey: kvsProgressKey)
        } else {
            kvs.removeObject(forKey: kvsProgressKey)
        }
        // Stamp the specific book that just changed (both remote + local mirror) so LWW can
        // resolve conflicts later — the local mirror records when WE last wrote it.
        if let bookId {
            let now = Date().timeIntervalSince1970
            var remoteStamps = remoteProgressStamps(); remoteStamps[bookId] = now
            writeRemoteProgressStamps(remoteStamps)
            var localStamps = localProgressStamps(); localStamps[bookId] = now
            writeLocalProgressStamps(localStamps)
        }
        kvs.synchronize()
    }

    /// Mirror the current local bookmarks map to iCloud (union is resolved on merge).
    func pushBookmarks() {
        guard started, let kvs else { return }
        if let data = defaults.data(forKey: bookmarksKey) {
            kvs.set(data, forKey: kvsBookmarksKey)
        } else {
            kvs.removeObject(forKey: kvsBookmarksKey)
        }
        kvs.synchronize()
    }

    /// Mirror the most-recently-opened book id (+ timestamp) to iCloud.
    func pushLastBook() {
        guard started, let kvs else { return }
        if let id = defaults.string(forKey: lastBookKey) {
            let now = Date().timeIntervalSince1970
            kvs.set(id, forKey: kvsLastBookKey)
            kvs.set(now, forKey: kvsLastBookStampKey)
            defaults.set(now, forKey: localLastBookStampKey)   // local mirror for LWW compare
        } else {
            kvs.removeObject(forKey: kvsLastBookKey)
        }
        kvs.synchronize()
    }

    /// Push everything currently local (used to seed a fresh cloud / new device on first run).
    private func pushAll() {
        guard started, let kvs else { return }
        if let data = defaults.data(forKey: progressKey) { kvs.set(data, forKey: kvsProgressKey) }
        if let data = defaults.data(forKey: bookmarksKey) { kvs.set(data, forKey: kvsBookmarksKey) }
        if let id = defaults.string(forKey: lastBookKey), kvs.string(forKey: kvsLastBookKey) == nil {
            kvs.set(id, forKey: kvsLastBookKey)
            kvs.set(Date().timeIntervalSince1970, forKey: kvsLastBookStampKey)
        }
        kvs.synchronize()
    }

    /// Force the cloud to adopt the CURRENT local data, stamped *now* so a later merge on this
    /// or another device treats it as the freshest write. Call this right after `BackupStore.restore`
    /// re-writes the local defaults: a plain `pushAll()` wouldn't override an existing remote (it
    /// only fills empty remote keys), and the remote's old per-book timestamps could otherwise win
    /// LWW and clobber the just-restored progress on the next sync. Re-stamping every restored book
    /// (and the last-book) makes the restore authoritative across the user's devices.
    ///
    /// SAFE WITHOUT iCLOUD: like every path here, it just writes into the empty local-backed KVS
    /// and `synchronize()` no-ops when there's no entitlement / iCloud account.
    func reseedFromLocal() {
        // Tolerate being called before `start()` (e.g. a restore early in launch): bring the
        // observer/merge wiring up first so the reseed isn't silently dropped by the `started` gate.
        if !started { start() }
        // No iCloud → nothing to reseed (and never touch the KVS APIs). The local restore already
        // happened; this is purely the cloud mirror, which doesn't exist without iCloud.
        guard let kvs else { return }

        let now = Date().timeIntervalSince1970

        // Progress: overwrite the remote blob with ours and re-stamp every book we hold so each
        // beats whatever the remote previously recorded.
        if let data = defaults.data(forKey: progressKey) {
            kvs.set(data, forKey: kvsProgressKey)
            let books = decodeProgress(data).keys
            var remoteStamps = remoteProgressStamps()
            var localStamps = localProgressStamps()
            for b in books { remoteStamps[b] = now; localStamps[b] = now }
            writeRemoteProgressStamps(remoteStamps)
            writeLocalProgressStamps(localStamps)
        } else {
            kvs.removeObject(forKey: kvsProgressKey)
        }

        // Bookmarks merge by union, so simply overwriting the remote with the restored set is safe.
        if let data = defaults.data(forKey: bookmarksKey) {
            kvs.set(data, forKey: kvsBookmarksKey)
        } else {
            kvs.removeObject(forKey: kvsBookmarksKey)
        }

        // Last-opened book: re-stamp now so this device's restored value wins LWW.
        if let id = defaults.string(forKey: lastBookKey) {
            kvs.set(id, forKey: kvsLastBookKey)
            kvs.set(now, forKey: kvsLastBookStampKey)
            defaults.set(now, forKey: localLastBookStampKey)
        }

        kvs.synchronize()
    }

    // MARK: - Merge (cloud → local)

    /// Merge whatever iCloud holds into the local defaults using the per-type policy above.
    /// Safe and idempotent: an empty remote leaves local untouched. No-op without iCloud (the
    /// `kvs?.` reads below would all see nil anyway, but bail early to be explicit).
    func mergeFromCloud() {
        guard kvs != nil else { return }
        mergeProgress()
        mergeBookmarks()
        mergeLastBook()
    }

    private func mergeProgress() {
        let remote = decodeProgress(kvs?.data(forKey: kvsProgressKey))
        guard !remote.isEmpty else { return }
        var local = decodeProgress(defaults.data(forKey: progressKey))
        let remoteStamps = remoteProgressStamps()
        let localStamps = localProgressStamps()
        var changed = false

        for (bookId, r) in remote {
            guard let l = local[bookId] else {
                local[bookId] = r; changed = true       // remote-only book → adopt it
                continue
            }
            if remoteWinsProgress(bookId: bookId, remote: r, local: l,
                                  remoteStamps: remoteStamps, localStamps: localStamps) {
                local[bookId] = r; changed = true
            }
        }
        if changed { writeProgress(local) }
    }

    /// LWW for one book's progress. When both sides carry a timestamp, the newer write wins.
    /// When timestamps are missing or equal (e.g. legacy records), fall back to "further along
    /// wins" (later chapter, else larger time) so a sync never rolls a listener backwards.
    private func remoteWinsProgress(bookId: String, remote r: ProgressEntry, local l: ProgressEntry,
                                    remoteStamps: [String: Double], localStamps: [String: Double]) -> Bool {
        let rs = remoteStamps[bookId], ls = localStamps[bookId]
        if let rs, let ls, rs != ls { return rs > ls }
        return aheadOf(r, l)
    }
    /// "Is a further along than b?" — later chapter wins; same chapter → larger time wins.
    private func aheadOf(_ a: ProgressEntry, _ b: ProgressEntry) -> Bool {
        a.chapter != b.chapter ? a.chapter > b.chapter : a.time > b.time
    }

    private func mergeBookmarks() {
        let remote = decodeBookmarks(kvs?.data(forKey: kvsBookmarksKey))
        guard !remote.isEmpty else { return }
        var local = decodeBookmarks(defaults.data(forKey: bookmarksKey))
        var changed = false

        for (bookId, rMarks) in remote {
            var set = local[bookId] ?? []
            let before = set.count
            for m in rMarks where !set.contains(where: { near($0, m) }) { set.append(m) }
            if set.count != before {
                local[bookId] = set.sorted { $0.chapter != $1.chapter ? $0.chapter < $1.chapter : $0.time < $1.time }
                changed = true
            }
        }
        if changed { writeBookmarks(local) }
    }

    /// Two bookmarks are "the same" if they're in the same chapter within ~1s — matches the
    /// dedupe tolerance `BookmarkStore` uses when adding, so a union doesn't create near-dupes.
    private func near(_ a: Bookmark, _ b: Bookmark) -> Bool {
        a.chapter == b.chapter && abs(a.time - b.time) < 1.0
    }

    private func mergeLastBook() {
        guard let kvs, let remoteId = kvs.string(forKey: kvsLastBookKey) else { return }
        // Only adopt the remote "last book" if it's strictly newer than ours; otherwise keep
        // the local one so opening the app on this device doesn't jump to another device's book
        // unless that device touched it more recently.
        let remoteStamp = kvs.double(forKey: kvsLastBookStampKey)
        let localStamp = defaults.double(forKey: localLastBookStampKey)
        if defaults.string(forKey: lastBookKey) == nil || remoteStamp > localStamp {
            defaults.set(remoteId, forKey: lastBookKey)
        }
    }

    // MARK: - Stamp helpers (remote in KVS, local mirror in defaults)

    private func remoteProgressStamps() -> [String: Double] {
        guard let data = kvs?.data(forKey: kvsProgressStampsKey),
              let map = try? JSONDecoder().decode([String: Double].self, from: data) else { return [:] }
        return map
    }
    private func writeRemoteProgressStamps(_ map: [String: Double]) {
        if let data = try? JSONEncoder().encode(map) { kvs?.set(data, forKey: kvsProgressStampsKey) }
    }
    private func localProgressStamps() -> [String: Double] {
        guard let data = defaults.data(forKey: localProgressStampsKey),
              let map = try? JSONDecoder().decode([String: Double].self, from: data) else { return [:] }
        return map
    }
    private func writeLocalProgressStamps(_ map: [String: Double]) {
        if let data = try? JSONEncoder().encode(map) { defaults.set(data, forKey: localProgressStampsKey) }
    }

    // MARK: - Codable bridges to the local blobs

    private func decodeProgress(_ data: Data?) -> [String: ProgressEntry] {
        guard let data, let map = try? JSONDecoder().decode([String: ProgressEntry].self, from: data) else { return [:] }
        return map
    }
    private func writeProgress(_ map: [String: ProgressEntry]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: progressKey)
    }
    private func decodeBookmarks(_ data: Data?) -> [String: [Bookmark]] {
        guard let data, let map = try? JSONDecoder().decode([String: [Bookmark]].self, from: data) else { return [:] }
        return map
    }
    private func writeBookmarks(_ map: [String: [Bookmark]]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: bookmarksKey)
    }
}
