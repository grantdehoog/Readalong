import Foundation
import Observation

/// A book the user is creating in the Create tab: the source split into chapters, the chosen
/// narrator, per-chapter generation state, and the cost picture. Persisted (as JSON in a FILE under
/// Caches — see `BookProjectStore`; NOT `UserDefaults`, because a real book's full text exceeds the
/// ~1 MB prefs limit) so a half-generated book survives leaving the tab or relaunching — generation
/// is chapter-by-chapter and resumable, so the project must outlive a single sheet.
///
/// The *audio* lives in the package folder under `ImportedBooks.booksDir` (written by
/// `BookPackageWriter`); the project only stores text + metadata + status, which is small.

/// Per-chapter generation status.
enum ChapterGenStatus: String, Codable {
    case pending        // not generated yet
    case generating     // a generation is in flight (transient; reset to pending/failed on relaunch)
    case done           // audio + sync written
    case failed         // last attempt failed; safe to retry
}

/// One chapter of a project: its title, full text, and generation status. The generated audio/sync
/// live on disk in the package; this is the source + bookkeeping.
struct ProjectChapter: Codable, Identifiable {
    var id: String
    var title: String
    var text: String
    var status: ChapterGenStatus
    /// Real measured duration (s) once generated, for display + the manifest. 0 until done.
    var duration: Double
    /// Number of TTS chunks the last successful generation produced (for display). 0 until done.
    var chunkCount: Int
    /// The `VoiceStore` voice id this chapter was generated with. Recorded at generation time so a
    /// chapter that's already `.done` keeps the voice it was made with even after the user switches
    /// the project's narrator for the *upcoming* chapters (task 4). Optional + `decodeIfPresent`,
    /// defaulting nil, so projects persisted before this field existed still decode.
    var voiceId: String?

    init(id: String = UUID().uuidString, title: String, text: String,
         status: ChapterGenStatus = .pending, duration: Double = 0, chunkCount: Int = 0,
         voiceId: String? = nil) {
        self.id = id; self.title = title; self.text = text
        self.status = status; self.duration = duration; self.chunkCount = chunkCount
        self.voiceId = voiceId
    }

    var chars: Int { text.count }
}

/// A whole creation project.
struct BookProject: Codable, Identifiable {
    var id: String
    var title: String
    var author: String
    /// The narrator chosen at *creation* time (so re-opening resolves a sensible default). The
    /// *provider* voice id + model are looked up live when generating.
    var voiceId: String?
    /// The narrator to use for the chapters NOT yet generated. The user can change this mid-project
    /// (task 4) without affecting chapters already `.done` — each chapter records its own `voiceId`
    /// when generated. Persisted so the choice survives leaving and resuming. Falls back to
    /// `voiceId` when nil (older projects + freshly-created ones before the user touches the picker).
    var currentVoiceId: String?
    var chapters: [ProjectChapter]
    var createdAt: Date
    /// The synthesis model id recorded in the package metadata (display string).
    var modelLabel: String
    /// The cleaned full book text (whole book, frontmatter-stripped) produced by the on-device cleaner
    /// at import, kept so the package can export a downloadable `<Slug>_clean.txt`. nil when cleaning
    /// didn't run (the cloud backend, or the cleaner was unreachable) — the export is then skipped.
    /// Optional + `decodeIfPresent` (defaulting nil) so projects persisted before this field existed
    /// still decode.
    var cleanText: String?

    init(id: String = UUID().uuidString, title: String, author: String,
         voiceId: String? = nil, currentVoiceId: String? = nil, chapters: [ProjectChapter] = [],
         modelLabel: String = "Qwen3-TTS Flash (cloud)", createdAt: Date = Date(),
         cleanText: String? = nil) {
        self.id = id; self.title = title; self.author = author
        self.voiceId = voiceId; self.currentVoiceId = currentVoiceId ?? voiceId
        self.chapters = chapters
        self.modelLabel = modelLabel; self.createdAt = createdAt
        self.cleanText = cleanText
    }

    var totalChars: Int { chapters.reduce(0) { $0 + $1.chars } }
    var generatedCount: Int { chapters.filter { $0.status == .done }.count }
    var allGenerated: Bool { !chapters.isEmpty && chapters.allSatisfy { $0.status == .done } }
    var anyGenerated: Bool { chapters.contains { $0.status == .done } }

    /// The effective narrator id for the next generation — the live `currentVoiceId`, or the
    /// creation-time `voiceId` if it was never set.
    var effectiveVoiceId: String? { currentVoiceId ?? voiceId }

    // MARK: - Next-chapter selection (task 3) — pure, so it's unit-testable

    /// The next chapter to offer for generation, **in order**: the first chapter that isn't already
    /// `.done` (covers a fresh project — Chapter 1 — and resuming mid-book). A `.failed` chapter
    /// counts as "not done", so a failure surfaces as the thing to retry next. Returns nil only when
    /// every chapter is generated.
    var nextChapterToGenerate: ProjectChapter? {
        chapters.first { $0.status != .done }
    }

    /// The chapters still to generate after `nextChapterToGenerate` (used for the "remaining book"
    /// cost/time picture, distinct from the single next press).
    var laterPendingChapters: [ProjectChapter] {
        guard let next = nextChapterToGenerate,
              let idx = chapters.firstIndex(where: { $0.id == next.id }) else { return [] }
        return chapters[(idx + 1)...].filter { $0.status != .done }
    }

    /// Every chapter not yet `.done` (the whole remaining workload).
    var pendingChapters: [ProjectChapter] { chapters.filter { $0.status != .done } }
}

/// Persists the user's in-progress book projects as JSON in a **file** under Caches (NOT
/// `UserDefaults`). A book project carries each chapter's *full text*, and a real book (East of
/// Eden ≈ 1.2 MB) exceeds tvOS's ~1 MB `UserDefaults`/`CFPreferences` byte-count limit — a write
/// that big fails AND corrupts the prefs domain, which on the next launch yields a BLANK SCREEN.
/// Files have no such limit, so the text is safe here.
///
/// On first run after this change a one-time migration moves any legacy blob from the old
/// `UserDefaults` key into the file and then ALWAYS deletes that key — clearing the oversized data
/// so a previously-corrupted install heals (the blank screen is cured). Generation status that was
/// `.generating` when the app died is reset to `.pending` on load (no generation survives a
/// relaunch), so the user can simply resume. Posts `didChange` on every write, exactly as before.
@MainActor
@Observable
final class BookProjectStore {
    static let didChange = Notification.Name("BookProjectStore.didChange")
    /// The LEGACY `UserDefaults` key the projects used to live under (the one that overflowed and
    /// corrupted prefs). We migrate off it and then always remove it (see `migrateLegacyIfNeeded`).
    private static let legacyStoreKey = "create.bookProjects.v1"

    /// Test/override hook: point the store's file at a scratch temp directory (parallels the old
    /// `defaults` suite override). When nil, the real Caches location is used.
    static var storageDirectoryOverride: URL?

    private(set) var projects: [BookProject] = []

    init() {
        // Heal a broken install BEFORE loading: migrate any legacy oversized blob to the file and
        // clear the prefs key no matter what (so the corrupted domain becomes healthy).
        Self.migrateLegacyIfNeeded()
        projects = Self.load()
    }

    // MARK: - File location

    /// The directory holding `projects.json` — the test override, else `Library/Caches/Readalong`.
    private static var storageDirectory: URL {
        if let override = storageDirectoryOverride { return override }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("Readalong", isDirectory: true)
    }
    private static var storageURL: URL { storageDirectory.appendingPathComponent("projects.json") }

    // MARK: - Load / persist (file-backed)

    private static func load() -> [BookProject] {
        guard let data = try? Data(contentsOf: storageURL),
              var decoded = try? JSONDecoder().decode([BookProject].self, from: data) else { return [] }
        // No in-flight generation survives a relaunch — demote stuck `.generating` to `.pending`.
        for i in decoded.indices {
            for j in decoded[i].chapters.indices where decoded[i].chapters[j].status == .generating {
                decoded[i].chapters[j].status = .pending
            }
        }
        return decoded
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(projects) {
            let dir = Self.storageDirectory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // Atomic so a crash mid-write can never leave a half-written (corrupt) file behind.
            try? data.write(to: Self.storageURL, options: .atomic)
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    // MARK: - Legacy recovery / migration

    /// One-time heal of installs that wrote projects into `UserDefaults` (where a big book overflowed
    /// the ~1 MB prefs limit and corrupted the domain → blank screen). If the new file doesn't exist
    /// yet but the legacy key holds decodable data, write it to the file. Then ALWAYS remove the
    /// legacy key — even if it was undecodable/oversized — so the prefs domain is cleaned up and the
    /// blank screen is cured. Defensive throughout: never crashes on bad/huge data.
    private static func migrateLegacyIfNeeded() {
        let defaults = UserDefaults.standard
        defer {
            // Clear the oversized blob no matter what (decoded or not) so prefs become healthy again.
            defaults.removeObject(forKey: legacyStoreKey)
        }
        // Don't overwrite an existing file (a newer file is authoritative).
        guard !FileManager.default.fileExists(atPath: storageURL.path) else { return }
        guard let data = defaults.data(forKey: legacyStoreKey),
              (try? JSONDecoder().decode([BookProject].self, from: data)) != nil else { return }
        let dir = storageDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: storageURL, options: .atomic)
    }

    func project(id: String) -> BookProject? { projects.first { $0.id == id } }

    func add(_ project: BookProject) {
        projects.append(project)
        persist()
    }

    /// Replace a project by id (no-op if absent). Used after editing chapters or a chapter's status.
    func update(_ project: BookProject) {
        guard let idx = projects.firstIndex(where: { $0.id == project.id }) else { return }
        projects[idx] = project
        persist()
    }

    /// Update one chapter's status/metadata in place (the hot path during generation).
    func setChapter(_ chapter: ProjectChapter, inProjectId projectId: String) {
        guard let pi = projects.firstIndex(where: { $0.id == projectId }),
              let ci = projects[pi].chapters.firstIndex(where: { $0.id == chapter.id }) else { return }
        projects[pi].chapters[ci] = chapter
        persist()
    }

    /// Set the narrator to use for a project's not-yet-generated chapters (task 4). Already-generated
    /// chapters keep the voice they were made with (recorded per-chapter), so this only affects the
    /// NEXT generations. No-op if the project is absent.
    func setCurrentVoice(_ voiceId: String?, inProjectId projectId: String) {
        guard let pi = projects.firstIndex(where: { $0.id == projectId }) else { return }
        projects[pi].currentVoiceId = voiceId
        persist()
    }

    /// Delete a project and its on-disk package (so a discarded in-progress book leaves nothing
    /// behind). The Library copy (if any chapters were generated) is removed too.
    func delete(id: String) {
        guard let idx = projects.firstIndex(where: { $0.id == id }) else { return }
        let p = projects[idx]
        BookPackageWriter.removePackage(projectId: p.id, title: p.title)
        projects.remove(at: idx)
        persist()
    }
}
