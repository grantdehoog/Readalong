import SwiftUI

/// A curated cover "art style": the two accent colors that drive the generated gradient
/// cover (see `GeneratedCover`). Picking one re-skins a book without touching the read-only
/// `Book` struct — the override lives at the view layer and is keyed by `bookId`.
///
/// `id` is a stable string slug (persisted in `UserDefaults`); the hex values are resolved
/// to `Color` at render time. Two accent hexes mirror `Book.accentHex` / `accent2Hex` so a
/// palette can stand in for a book's own colors 1:1.
struct CoverPalette: Identifiable, Equatable {
    let id: String
    let name: String
    let accentHex: UInt32
    let accent2Hex: UInt32

    var accent: Color { Color(hex: accentHex) }
    var accent2: Color { Color(hex: accent2Hex) }

    /// The built-in styles offered in the picker. "Cyan/Green" matches the app's default
    /// accents (Brand.accent / Brand.accent2) so it reads as "the original look".
    static let presets: [CoverPalette] = [
        CoverPalette(id: "cyan-green", name: "Cyan/Green", accentHex: 0x65D1FF, accent2Hex: 0xB6F09C),
        CoverPalette(id: "sunset",     name: "Sunset",     accentHex: 0xFF8A5C, accent2Hex: 0xFFD27A),
        CoverPalette(id: "forest",     name: "Forest",     accentHex: 0x57C271, accent2Hex: 0xC8E89B),
        CoverPalette(id: "grape",      name: "Grape",      accentHex: 0xA985FF, accent2Hex: 0xE8A6FF),
        CoverPalette(id: "rose",       name: "Rose",       accentHex: 0xFF7DA8, accent2Hex: 0xFFC2D6),
        CoverPalette(id: "ocean",      name: "Ocean",      accentHex: 0x4FA8FF, accent2Hex: 0x8FE3FF),
        CoverPalette(id: "ember",      name: "Ember",      accentHex: 0xFF6B6B, accent2Hex: 0xFFB36B),
        CoverPalette(id: "mono",       name: "Mono",       accentHex: 0xB8C0CC, accent2Hex: 0xE6ECF2),
    ]

    static func preset(id: String) -> CoverPalette? { presets.first { $0.id == id } }
}

/// Persists per-book cover overrides in `UserDefaults`, so a re-skinned cover survives relaunch
/// like progress/bookmarks do. Two kinds of override, with a precedence:
///
///   1. **Custom image** (issue #5, Wi-Fi upload) — a user-supplied image file, copied into a
///      covers dir under Caches; `imageURL(for:)` returns it. Wins over everything.
///   2. **Palette** — a chosen `CoverPalette` id; `CoverView`/`GeneratedCover` then render the
///      generated gradient in those colors (even for a book that ships a real cover — the user
///      explicitly chose the generated style).
///   3. Otherwise the book's own artwork (bundled asset, imported image, or generated gradient).
///
/// Clearing returns the book to its default artwork (and deletes any stored custom image).
enum CoverStore {
    private static let key = "coverOverrides.v1"          // bookId → palette id
    private static let imageKey = "coverImages.v1"        // bookId → image file name (in coversDir)

    /// Posted after any change so views (which read overrides at render time) can refresh.
    static let didChange = Notification.Name("CoverStore.didChange")

    /// Backing store. A `var` only so tests can point it at a scratch suite.
    static var defaults: UserDefaults = .standard

    /// Where uploaded custom cover images live. Caches is the only persistently-writable location
    /// on tvOS (Application Support / Documents are read-only on device), matching `ImportedBooks`.
    static var coversDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Readalong/Covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: palette override

    /// The palette overriding `bookId`, or `nil`. (A custom image, if present, takes precedence
    /// at the view layer regardless of this.)
    static func override(for bookId: String) -> CoverPalette? {
        guard let id = all()[bookId] else { return nil }
        return CoverPalette.preset(id: id)
    }

    /// Re-skin a book with a palette (persists + notifies). Choosing a palette clears any custom
    /// image so the two overrides never fight — the latest explicit choice wins.
    static func set(_ palette: CoverPalette, for bookId: String) {
        clearImage(for: bookId, notify: false)
        var map = all()
        map[bookId] = palette.id
        write(map)
    }

    // MARK: custom image override

    /// The custom cover image for `bookId`, or `nil`. Highest-precedence cover source.
    static func imageURL(for bookId: String) -> URL? {
        guard let name = allImages()[bookId] else { return nil }
        let url = coversDir.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Re-assert the existing custom image as the active cover (used by the picker's "uploaded
    /// image" swatch). The image already lives in the covers dir, so this just guarantees it wins:
    /// it clears any palette override and notifies so views redraw. No-op (returns false) if there
    /// is no stored image. Cheap and idempotent — safe to call when the image is already active.
    @discardableResult
    static func reselectImage(for bookId: String) -> Bool {
        guard imageURL(for: bookId) != nil else { return false }
        // Clear any palette so the image is unambiguously on top, then notify.
        var palettes = all()
        if palettes.removeValue(forKey: bookId) != nil,
           let encoded = try? JSONEncoder().encode(palettes) { defaults.set(encoded, forKey: key) }
        NotificationCenter.default.post(name: didChange, object: nil)
        return true
    }

    /// Adopt `url` (a just-uploaded image) as `bookId`'s custom cover: copy it into the covers
    /// dir under a stable per-book name, record it, and clear any palette override (a custom
    /// image supersedes a re-skin). Persists + notifies. Returns false if the copy fails.
    @discardableResult
    static func setImage(bookId: String, url: URL) -> Bool {
        let ext = url.pathExtension.isEmpty ? "img" : url.pathExtension.lowercased()
        guard let data = try? Data(contentsOf: url) else { return false }
        return setImage(bookId: bookId, data: data, ext: ext)
    }

    /// Adopt raw image `data` (already in memory) as `bookId`'s custom cover. This is the
    /// preferred path for the Wi-Fi upload: the bytes are read off the upload socket up-front, so
    /// adoption no longer depends on the server's temp staging file still existing — that file is
    /// deleted the moment the upload sheet closes (`UploadServer.stop()`), which was racing the
    /// deferred copy and leaving the cover unchanged on device. Writes the bytes into the covers
    /// dir under a stable per-book name, clears any palette override (image wins), persists +
    /// notifies. Returns false if the write fails. `ext` is the image file extension (no dot).
    @discardableResult
    static func setImage(bookId: String, data: Data, ext: String) -> Bool {
        let safeExt = ext.isEmpty ? "img" : ext.lowercased()
        // Per-book name keyed by a slug + a fresh token so a re-upload doesn't collide with the
        // old file still on disk (and so the changed path busts any cached image).
        let name = slug(bookId) + "-" + UUID().uuidString.prefix(6) + "." + safeExt
        let dest = coversDir.appendingPathComponent(name)
        do {
            try data.write(to: dest, options: .atomic)
        } catch { return false }

        // Drop the palette override (image wins) and remove any prior image file for this book.
        var palettes = all()
        palettes.removeValue(forKey: bookId)
        if let encoded = try? JSONEncoder().encode(palettes) { defaults.set(encoded, forKey: key) }
        removeImageFile(for: bookId)

        var images = allImages()
        images[bookId] = name
        writeImages(images)
        return true
    }

    // MARK: clearing

    /// Drop ALL of a book's overrides (palette + custom image) and delete the image file,
    /// returning it to its default artwork (persists + notifies).
    static func clear(for bookId: String) {
        var map = all()
        let hadPalette = map.removeValue(forKey: bookId) != nil
        if hadPalette, let data = try? JSONEncoder().encode(map) { defaults.set(data, forKey: key) }
        let hadImage = clearImage(for: bookId, notify: false)
        if hadPalette || hadImage { NotificationCenter.default.post(name: didChange, object: nil) }
    }

    /// Drop just the custom image (used internally; `clear` removes both kinds). Returns whether
    /// anything was removed. `notify` lets callers batch a single notification.
    @discardableResult
    private static func clearImage(for bookId: String, notify: Bool) -> Bool {
        var images = allImages()
        guard images.removeValue(forKey: bookId) != nil else { return false }
        removeImageFile(for: bookId)
        writeImages(images, notify: notify)
        return true
    }

    private static func removeImageFile(for bookId: String) {
        guard let name = allImages()[bookId] else { return }
        try? FileManager.default.removeItem(at: coversDir.appendingPathComponent(name))
    }

    // MARK: storage

    private static func all() -> [String: String] {
        guard let data = defaults.data(forKey: key),
              let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return map
    }
    private static func write(_ map: [String: String]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    private static func allImages() -> [String: String] {
        guard let data = defaults.data(forKey: imageKey),
              let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return map
    }
    private static func writeImages(_ map: [String: String], notify: Bool = true) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: imageKey)
        if notify { NotificationCenter.default.post(name: didChange, object: nil) }
    }

    private static func slug(_ s: String) -> String {
        String(s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(40))
    }
}
