import SwiftUI

// MARK: - Library store (bundled + imported books)

@MainActor
@Observable
final class LibraryStore {
    /// All books in the library, *unsorted* (bundled first, then imported). The library view
    /// reads `sorted` for display; this raw list is the input to whatever sort mode is active.
    var books: [Book]
    var importing = false
    var importError: String?

    init() { books = Catalog.bundled + ImportedBooks.loadAll() }

    func reload() { books = Catalog.bundled + ImportedBooks.loadAll() }

    /// Books ordered for display per the user's chosen `LibrarySort` (persisted in
    /// `LibrarySortStore`). `.custom` honours `BookOrderStore`; `.recent` orders by last-opened
    /// (see `RecencyStore`) with never-opened books falling back to title order; alpha modes
    /// sort by title. The view re-reads this when sort/order/recency stores post a change.
    var sorted: [Book] {
        switch LibrarySortStore.current {
        case .alpha:
            return books.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .reverseAlpha:
            return books.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedDescending }
        case .recent:
            // Most-recent first; books never opened sort after, in title order. Comparing on a
            // single title-sorted base list keeps the never-opened tail stable.
            let byTitle = books.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            return byTitle.sorted { a, b in
                switch (RecencyStore.lastOpened(a.id), RecencyStore.lastOpened(b.id)) {
                case let (da?, db?): return da > db     // both opened → newer first
                case (_?, nil):      return true        // opened before never-opened
                case (nil, _?):      return false
                case (nil, nil):     return false       // neither opened → keep title order
                }
            }
        case .custom:
            return BookOrderStore.apply(to: books)
        }
    }

    func removeImported(_ book: Book) {
        guard book.isImported else { return }
        ImportedBooks.delete(bookId: book.id)
        ProgressStore.forget(bookId: book.id)
        BookmarkStore.forget(bookId: book.id)
        RecencyStore.forget(book.id)
        BookOrderStore.forget(book.id)
        CoverStore.clear(for: book.id)        // also drop any custom artwork/palette override
        reload()
    }

    func importPackage(from urlString: String) async {
        importError = nil
        importing = true
        defer { importing = false }
        do {
            _ = try await ImportedBooks.download(manifestURL: urlString)
            reload()
        } catch {
            importError = error.localizedDescription
        }
    }
}

// MARK: - Importable package format (readalong.json)

struct ReadalongPackage: Codable {
    var schema: String?
    var title: String
    var author: String
    var model: String
    var voice: String
    var accent: String?
    var cover: String?
    var audio: String?                 // v2: one combined audio file for the whole book
    var chapters: [Chap]
    struct Chap: Codable {
        var title: String
        var audio: String?             // v1: per-chapter audio file
        var sync: String?              // v1: per-chapter sync.json
        var start: Double?             // v2: offset (s) of this chapter into the combined audio
        var duration: Double?          // v2
        var segments: [Seg]?           // v2: inline timeline, 0-based within the chapter
        struct Seg: Codable { var start: Double; var end: Double; var text: String }
    }
    /// v2 = self-contained: one top-level `audio` + chapters carry inline `segments`.
    var isV2: Bool { audio != nil && (chapters.first?.segments != nil) }
}

enum ImportedBooks {
    static var booksDir: URL {
        // tvOS only grants persistent write access to Library/Caches; Application Support and
        // Documents are read-only on device, so writing a book there fails with a permission
        // error (works on the Mac-based simulator, fails on a real Apple TV).
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Readalong/Books", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Rebuild Books from previously-imported package folders on disk.
    static func loadAll() -> [Book] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: booksDir, includingPropertiesForKeys: nil)
        else { return [] }
        return entries.compactMap { folder -> Book? in
            guard folder.hasDirectoryPath else { return nil }
            let manifestURL = folder.appendingPathComponent("readalong.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  let pkg = try? JSONDecoder().decode(ReadalongPackage.self, from: data)
            else { return nil }
            return book(from: pkg, folder: folder, id: "import-" + folder.lastPathComponent)
        }
        .sorted { $0.title < $1.title }
    }

    /// Download a package (readalong.json + referenced files) and persist it.
    static func download(manifestURL urlString: String) async throws -> Book {
        guard let manifestURL = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              manifestURL.scheme != nil else { throw ImportError.badURL }
        let base = manifestURL.deletingLastPathComponent()

        let (mData, _) = try await URLSession.shared.data(from: manifestURL)
        var pkg = try JSONDecoder().decode(ReadalongPackage.self, from: mData)

        let folderName = slug(pkg.title) + "-" + UUID().uuidString.prefix(6)
        let folder = booksDir.appendingPathComponent(String(folderName), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        func fetch(_ ref: String, _ localName: String) async throws -> String {
            let src: URL
            if ref.hasPrefix("http://") || ref.hasPrefix("https://") {
                guard let u = URL(string: ref) else { throw ImportError.invalid("bad file URL: \(ref)") }
                src = u
            } else {
                src = base.appendingPathComponent(ref)
            }
            let (d, _) = try await URLSession.shared.data(from: src)
            try d.write(to: folder.appendingPathComponent(localName))
            return localName
        }

        // download referenced files; rewrite refs to local names
        if let cover = pkg.cover {
            let localCover = try await fetch(cover, "cover" + ext(cover, "jpg"))
            // Cap the cover the same way the Wi-Fi import does (small portrait artwork, not a huge
            // photo). Enforced here too so a remote manifest can't write an unbounded image to disk.
            let coverURL = folder.appendingPathComponent(localCover)
            let coverSize = (try? coverURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if coverSize > UploadServer.maxCoverBytes {
                try? FileManager.default.removeItem(at: folder)
                let mb = Double(coverSize) / 1_048_576
                throw ImportError.invalid(String(format: "the cover image is %.1f MB — covers must be 5 MB or smaller.", mb))
            }
            pkg.cover = localCover
        }
        if pkg.isV2, let audio = pkg.audio {
            pkg.audio = try await fetch(audio, "audio" + ext(audio, "wav"))   // v2: one combined audio, inline timing
        } else {
            for i in pkg.chapters.indices {
                if let a = pkg.chapters[i].audio {
                    pkg.chapters[i].audio = try await fetch(a, "ch\(i)" + ext(a, "wav"))
                }
                if let s = pkg.chapters[i].sync {
                    pkg.chapters[i].sync = try await fetch(s, "ch\(i).sync.json")
                }
            }
        }
        let norm = try JSONEncoder().encode(pkg)
        try norm.write(to: folder.appendingPathComponent("readalong.json"))

        guard let b = book(from: pkg, folder: folder, id: "import-" + folder.lastPathComponent)
        else { throw ImportError.badPackage }
        return b
    }

    /// Install a package whose files were uploaded into a local `staging` folder
    /// (contains readalong.json + the referenced wav/sync/cover files).
    static func installFromStaging(_ staging: URL) throws -> Book {
        let fm = FileManager.default
        let manifest = staging.appendingPathComponent("readalong.json")
        guard fm.fileExists(atPath: manifest.path) else { throw ImportError.missingManifest }
        guard let data = try? Data(contentsOf: manifest),
              var pkg = try? JSONDecoder().decode(ReadalongPackage.self, from: data)
        else { throw ImportError.badManifest }

        guard !pkg.title.trimmingCharacters(in: .whitespaces).isEmpty else { throw ImportError.invalid("readalong.json is missing a \"title\".") }
        guard !pkg.chapters.isEmpty else { throw ImportError.invalid("readalong.json lists no chapters.") }

        // If the manifest doesn't name a cover but exactly one image file was uploaded,
        // adopt it automatically as the artwork (issue #8).
        if pkg.cover == nil {
            let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp"]
            let images = ((try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? [])
                .filter { imageExts.contains($0.pathExtension.lowercased()) }
            if images.count == 1 { pkg.cover = images[0].lastPathComponent }
        }

        // Verify every referenced file was uploaded (match by basename).
        func staged(_ ref: String) -> URL { staging.appendingPathComponent((ref as NSString).lastPathComponent) }
        var missing: [String] = []
        if pkg.isV2 {
            // v2: just the one combined audio (+ optional cover) — timing is inline.
            if let audio = pkg.audio, !fm.fileExists(atPath: staged(audio).path) { missing.append((audio as NSString).lastPathComponent) }
            else if pkg.audio == nil { throw ImportError.invalid("readalong.json (v2) is missing \"audio\".") }
        } else {
            for ch in pkg.chapters {
                if let a = ch.audio, !fm.fileExists(atPath: staged(a).path) { missing.append((a as NSString).lastPathComponent) }
                if let s = ch.sync, !fm.fileExists(atPath: staged(s).path) { missing.append((s as NSString).lastPathComponent) }
            }
        }
        if let cover = pkg.cover, !fm.fileExists(atPath: staged(cover).path) { missing.append((cover as NSString).lastPathComponent) }
        guard missing.isEmpty else { throw ImportError.missingFiles(missing) }

        // Cap the cover image (it should be small portrait artwork, not a huge photo).
        if let cover = pkg.cover {
            let coverSize = (try? staged(cover).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if coverSize > UploadServer.maxCoverBytes {
                let mb = Double(coverSize) / 1_048_576
                throw ImportError.invalid(String(format: "the cover image is %.1f MB — covers must be 5 MB or smaller.", mb))
            }
        }

        let folderName = slug(pkg.title) + "-" + UUID().uuidString.prefix(6)
        let folder = booksDir.appendingPathComponent(String(folderName), isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        func copy(_ ref: String, _ localName: String) throws -> String {
            let dest = folder.appendingPathComponent(localName)
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: staged(ref), to: dest)
            return localName
        }
        if let cover = pkg.cover { pkg.cover = try copy(cover, "cover" + ext(cover, "jpg")) }
        if pkg.isV2, let audio = pkg.audio {
            pkg.audio = try copy(audio, "audio" + ext(audio, "wav"))   // chapters keep their inline segments
        } else {
            for i in pkg.chapters.indices {
                if let a = pkg.chapters[i].audio { pkg.chapters[i].audio = try copy(a, "ch\(i)" + ext(a, "wav")) }
                if let s = pkg.chapters[i].sync { pkg.chapters[i].sync = try copy(s, "ch\(i).sync.json") }
            }
        }
        try JSONEncoder().encode(pkg).write(to: folder.appendingPathComponent("readalong.json"))

        guard let b = book(from: pkg, folder: folder, id: "import-" + folder.lastPathComponent) else {
            try? fm.removeItem(at: folder)
            throw ImportError.badPackage
        }
        guard b.chapters.contains(where: { !$0.segments.isEmpty }) else {
            try? fm.removeItem(at: folder)
            throw ImportError.invalid("the sync file(s) contained no timed segments.")
        }
        clearStaging(staging)
        return b
    }

    static func delete(bookId: String) {
        let name = String(bookId.dropFirst("import-".count))
        try? FileManager.default.removeItem(at: booksDir.appendingPathComponent(name))
    }

    /// On-disk size (bytes) of an imported book's folder, for Storage management.
    static func size(of book: Book) -> Int64 {
        guard book.isImported else { return 0 }
        let folder = booksDir.appendingPathComponent(String(book.id.dropFirst("import-".count)))
        return byteSize(of: folder)
    }

    private static func byteSize(of url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileSizeKey]
        guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in en {
            let v = try? f.resourceValues(forKeys: Set(keys))
            total += Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
        }
        return total
    }

    static func clearStaging(_ staging: URL) {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: f)
        }
    }

    // MARK: helpers

    private static func book(from pkg: ReadalongPackage, folder: URL, id: String) -> Book? {
        let chapters: [Chapter]
        if pkg.isV2, let audioFile = pkg.audio {
            // v2: every chapter shares one combined audio; timing is inline.
            let audioURL = folder.appendingPathComponent(audioFile)
            chapters = pkg.chapters.enumerated().map { i, ch in
                let segs = (ch.segments ?? []).enumerated().map { j, s in
                    SyncSegment(index: j, start: s.start, end: s.end, text: SyncLoader.clean(s.text))
                }
                let dur = ch.duration ?? (segs.last?.end ?? 0)
                return Chapter(id: "\(id)-c\(i)", title: ch.title, audioResource: nil,
                               audioURL: audioURL, segments: segs, duration: dur,
                               audioStart: ch.start ?? 0)
            }
        } else {
            // v1: per-chapter audio + sync files.
            chapters = pkg.chapters.enumerated().map { i, ch in
                let syncURL = folder.appendingPathComponent(ch.sync ?? "")
                let (segs, dur) = SyncLoader.fromURL(syncURL)
                return Chapter(id: "\(id)-c\(i)", title: ch.title, audioResource: nil,
                               audioURL: folder.appendingPathComponent(ch.audio ?? ""),
                               segments: segs, duration: dur)
            }
        }
        guard !chapters.isEmpty else { return nil }
        let accent = hex(pkg.accent) ?? 0x65D1FF
        return Book(id: id, title: displayTitle(pkg.title), author: pkg.author, model: pkg.model, voice: pkg.voice,
                    coverAsset: nil,
                    coverURL: pkg.cover.map { folder.appendingPathComponent($0) },
                    accentHex: accent, accent2Hex: 0xB6F09C, chapters: chapters)
    }

    private static func ext(_ name: String, _ fallback: String) -> String {
        let e = (name as NSString).pathExtension
        return "." + (e.isEmpty ? fallback : e)
    }
    private static func hex(_ s: String?) -> UInt32? {
        guard var s else { return nil }
        s = s.replacingOccurrences(of: "#", with: "")
        return UInt32(s, radix: 16)
    }
    private static func slug(_ s: String) -> String {
        String(s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }).prefix(24).description
    }
    private static func displayTitle(_ title: String) -> String {
        title.replacingOccurrences(of: #"\s*\(Sample Import\)\s*$"#,
                                    with: "",
                                    options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum ImportError: LocalizedError {
        case badURL, badPackage, missingManifest, badManifest
        case invalid(String), missingFiles([String])
        var errorDescription: String? {
            switch self {
            case .badURL: return "That doesn't look like a valid URL to a readalong.json file."
            case .badPackage: return "The package couldn't be read."
            case .missingManifest: return "No readalong.json was uploaded. Include it with your files."
            case .badManifest: return "readalong.json couldn't be parsed — check it's valid JSON."
            case .invalid(let why): return "Invalid package — \(why)"
            case .missingFiles(let names):
                return "These referenced files weren't uploaded: \(names.joined(separator: ", "))."
            }
        }
    }
}
