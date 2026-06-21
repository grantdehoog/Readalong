import Foundation

extension Notification.Name {
    /// Posted after a successful `BackupStore.restore` so observers (Settings, the library)
    /// can refresh anything that reads the restored defaults right away.
    static let readalongDataRestored = Notification.Name("readalongDataRestored")
}

/// Portable backup of the user's Readalong data — progress, bookmarks, and settings —
/// as a single self-contained JSON envelope. On brand: backups stay on the device (or in
/// the user's own hands as text), never on a server.
///
/// It reads the KNOWN `UserDefaults` keys directly rather than going through the stores,
/// so it stays decoupled from `ProgressStore` / `BookmarkStore` internals. The `Data`
/// blobs (which are themselves JSON) are base64-encoded inside the envelope so the whole
/// thing is plain, copy-pasteable JSON. `restore` writes the values back, tolerating any
/// missing key, so it round-trips safely and never throws on a partial backup.
enum BackupStore {
    /// Backing store. A `var` only so tests can point it at a scratch suite.
    static var defaults: UserDefaults = .standard

    /// Bump if the envelope shape ever changes; `restore` checks it's something it understands.
    static let version = 1

    // The known Readalong defaults, grouped by their stored type. "lastBookId.v1" is a
    // String (the id of the last-opened book); "bookProgress.v1" / "bookmarks.v1" are
    // JSON `Data` blobs; the rest are appearance scalars.

    /// Keys holding `String` scalars. (`appLanguage` is the chosen interface language;
    /// it round-trips so a restored device comes back in the same language.)
    private static let stringKeys = ["lastBookId.v1", "themeMode", "readingFont", "appLanguage"]
    /// Keys holding `Double` scalars. (The playback prefs — narration speed + skip intervals —
    /// round-trip so a restored device comes back with the same listening setup.)
    private static let doubleKeys = ["fontScale", "playbackRate.v1", "skipBack.v1", "skipForward.v1"]
    /// Keys holding `Data` blobs (base64 in the envelope). `coverOverrides.v1` carries the
    /// per-book artwork re-skins so custom covers survive a backup/restore too.
    private static let blobKeys = ["bookProgress.v1", "bookmarks.v1", "coverOverrides.v1"]

    // MARK: - Envelope

    /// Versioned, Codable backup envelope. Optionals everywhere so a backup that predates a
    /// key — or is missing one — still decodes cleanly.
    struct Envelope: Codable {
        var version: Int
        var createdAt: Date
        /// String scalars by key.
        var strings: [String: String]
        /// Double scalars by key.
        var doubles: [String: Double]
        /// Base64-encoded `Data` blobs by key.
        var blobs: [String: String]
    }

    // MARK: - Export

    /// Build a backup envelope from the current defaults.
    static func makeEnvelope() -> Envelope {
        var strings: [String: String] = [:]
        for k in stringKeys { if let v = defaults.string(forKey: k) { strings[k] = v } }

        var doubles: [String: Double] = [:]
        for k in doubleKeys where defaults.object(forKey: k) != nil {
            doubles[k] = defaults.double(forKey: k)
        }

        var blobs: [String: String] = [:]
        for k in blobKeys { if let d = defaults.data(forKey: k) { blobs[k] = d.base64EncodedString() } }

        return Envelope(version: version, createdAt: Date(),
                        strings: strings, doubles: doubles, blobs: blobs)
    }

    /// Serialize a backup to pretty-printed, copy-pasteable JSON `Data`.
    static func exportJSON() -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        // makeEnvelope() never produces a non-encodable value, so this can't realistically
        // fail; fall back to an empty object rather than forcing the caller to handle it.
        return (try? enc.encode(makeEnvelope())) ?? Data("{}".utf8)
    }

    /// Backup file name inside whichever directory we land in (local Caches or iCloud Documents).
    private static let backupFileName = "backup.json"

    /// On-device path for the written backup. tvOS only grants persistent write access to
    /// `Library/Caches`, so the LOCAL backup lands there (same place imported books live). This
    /// is always available and is the fallback when iCloud is off.
    static var localBackupFileURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Readalong", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(backupFileName)
    }

    /// Kept as the legacy public name (the local path) so existing callers keep compiling.
    static var backupFileURL: URL { localBackupFileURL }

    /// Path inside the user's **iCloud Drive** (the app's ubiquity container's `Documents`),
    /// or `nil` when iCloud is unavailable (no entitlement / not signed in). Putting the file in
    /// `Documents` means it shows up in iCloud Drive and syncs to the user's other devices for
    /// free — exactly the "use the free iCloud storage" goal.
    ///
    /// To enable: turn on iCloud > iCloud Documents capability in Xcode. Without that entitlement
    /// `url(forUbiquityContainerIdentifier:)` returns nil here and everything falls back to local.
    static var iCloudBackupFileURL: URL? {
        // `forUbiquityContainerIdentifier: nil` = the app's default container; this call also
        // performs first-time container setup, so it's done off the main thread by callers.
        guard let container = FileManager.default.url(forUbiquityContainerIdentifier: nil) else { return nil }
        let docs = container.appendingPathComponent("Documents", isDirectory: true)
        try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        return docs.appendingPathComponent(backupFileName)
    }

    /// True when an iCloud ubiquity container is reachable (the Documents capability is on AND the
    /// user is signed in). Used by the UI to tell the user where the backup actually went.
    static var isICloudAvailable: Bool { iCloudBackupFileURL != nil }

    /// Where a backup was written.
    enum Destination { case iCloud, local }

    /// Write the backup JSON, preferring the user's **iCloud Drive** and falling back to local
    /// Caches when iCloud is unavailable. Returns (url, json, destination) so the UI can say where
    /// it landed and whether it'll sync to other devices.
    ///
    /// We also keep a local copy when writing to iCloud: it's a cheap safety net (iCloud sync can
    /// lag) and means Restore-from-this-device still works offline.
    @discardableResult
    static func writeBackupFile() throws -> (url: URL, json: Data, destination: Destination) {
        let json = exportJSON()

        if let cloudURL = iCloudBackupFileURL {
            try json.write(to: cloudURL, options: .atomic)
            try? json.write(to: localBackupFileURL, options: .atomic)   // best-effort local mirror
            return (cloudURL, json, .iCloud)
        }

        let url = localBackupFileURL
        try json.write(to: url, options: .atomic)
        return (url, json, .local)
    }

    /// Read the most recent backup JSON written by this app, if any. Prefers the iCloud copy when
    /// it's present (it's the cross-device one), else the local copy. Returns `nil` when neither
    /// exists. Used by Restore to offer "restore the backup on this device / from iCloud" without
    /// pasting JSON by hand.
    static func readSavedBackup() -> (data: Data, destination: Destination)? {
        if let cloudURL = iCloudBackupFileURL {
            // Make sure the file is actually downloaded before reading (iCloud may keep it as a
            // placeholder). Best-effort: if the coordinated download isn't ready we just fall
            // through to whatever bytes (if any) are already present, then to the local copy.
            try? FileManager.default.startDownloadingUbiquitousItem(at: cloudURL)
            if let data = try? Data(contentsOf: cloudURL), !data.isEmpty {
                return (data, .iCloud)
            }
        }
        if let data = try? Data(contentsOf: localBackupFileURL), !data.isEmpty {
            return (data, .local)
        }
        return nil
    }

    // MARK: - Restore

    enum RestoreError: LocalizedError {
        case notJSON
        case unsupportedVersion(Int)
        var errorDescription: String? {
            switch self {
            case .notJSON:
                return "That doesn't look like a Readalong backup — it isn't valid backup JSON."
            case .unsupportedVersion(let v):
                return "This backup was made by a newer version of Readalong (format \(v)). Update the app, then try again."
            }
        }
    }

    /// Restore from backup JSON, writing every present key back into defaults. Tolerant of
    /// missing keys (only writes what's there) and never partially corrupts state.
    @discardableResult
    static func restore(from data: Data) throws -> Summary {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let env = try? dec.decode(Envelope.self, from: data) else { throw RestoreError.notJSON }
        guard env.version <= version else { throw RestoreError.unsupportedVersion(env.version) }

        for (k, v) in env.strings where stringKeys.contains(k) { defaults.set(v, forKey: k) }
        for (k, v) in env.doubles where doubleKeys.contains(k) { defaults.set(v, forKey: k) }
        for (k, b64) in env.blobs where blobKeys.contains(k) {
            if let blob = Data(base64Encoded: b64) { defaults.set(blob, forKey: k) }
        }
        // The interface language is applied through Apple's `AppleLanguages` override, which
        // `ThemeManager` normally writes on change. A raw restore bypasses that didSet, so
        // mirror its rule here (see `ThemeManager.applyLanguage`) — otherwise a restored
        // device would show the right picker selection but relaunch in the old language.
        switch env.strings["appLanguage"] {
        case nil, "system": defaults.removeObject(forKey: "AppleLanguages")
        case let code?:     defaults.set([code], forKey: "AppleLanguages")
        }
        // Re-seed the user's iCloud key-value store from the freshly-restored local data, stamped
        // *now*, so a later cross-device merge treats this restore as authoritative instead of
        // letting an older remote record win LWW and roll the just-restored progress back. No-op
        // without the iCloud entitlement. (CloudSync is @MainActor; hop over to call it.)
        Task { @MainActor in CloudSync.shared.reseedFromLocal() }
        NotificationCenter.default.post(name: .readalongDataRestored, object: nil)
        // A restore can bring back per-book cover palette overrides (`coverOverrides.v1`). The
        // library/cover picker only redraw covers on `CoverStore.didChange`, not on the generic
        // restore signal, so post it too — otherwise restored palettes wouldn't appear until relaunch.
        NotificationCenter.default.post(name: CoverStore.didChange, object: nil)
        return summary(of: env)
    }

    // MARK: - Summary (for the confirmation UI)

    /// A human-friendly count of what a backup contains, for the success sheet.
    struct Summary {
        var books: Int
        var bookmarks: Int
    }

    /// Summarize the live defaults (used right after a backup is written).
    static func currentSummary() -> Summary { summary(of: makeEnvelope()) }

    /// Summarize an envelope by decoding its embedded progress/bookmark blobs.
    static func summary(of env: Envelope) -> Summary {
        let books = decodeMapCount(env.blobs["bookProgress.v1"])
        let bookmarks = decodeBookmarkCount(env.blobs["bookmarks.v1"])
        return Summary(books: books, bookmarks: bookmarks)
    }

    // Count top-level keys of the base64'd JSON-object blob (e.g. one entry per book).
    private static func decodeMapCount(_ b64: String?) -> Int {
        guard let b64, let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 0 }
        return obj.count
    }

    // Bookmarks are stored as [bookId: [Bookmark]]; sum the arrays across books.
    private static func decodeBookmarkCount(_ b64: String?) -> Int {
        guard let b64, let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 0 }
        return obj.values.reduce(0) { $0 + (($1 as? [Any])?.count ?? 0) }
    }
}
