import Foundation
import Observation

// MARK: - Background generation coordinator (task 5)

/// The persistent owner of book generation, injected once at the app level (`RootView`) so it
/// **outlives the Create-a-Book sheet** (and the Create tab). The sheet used to own the running
/// `BookGenerator` and its `Task`, so dismissing it tore down the generation — the user couldn't
/// leave the scene while a chapter rendered. Moving the work here fixes that: the sheet only *drives*
/// and *observes* the coordinator; closing the sheet leaves the coordinator (and its Task) running,
/// and re-opening the project re-binds to the same live state.
///
/// Responsibilities:
///   * Hold a single `BookGenerator` (one generation at a time, like before) and start a chapter on a
///     detached-from-the-sheet `Task` that this object retains.
///   * Track which project/chapter is generating so a returning view can show progress for the right
///     row, and so a second project can't start while one is in flight.
///   * On finish (a chapter completes, or the whole book does), post `.bookGenerationFinished`
///     carrying the title/author + what finished — the app-wide toast in `RootView` shows it, and the
///     Library is reloaded so the new audio appears.
///
/// `@MainActor @Observable`: the UI binds to `generator.progress`/`phase`/`spentUSD`/the live counters
/// directly, and `isBusy`/`activeChapterId` here. Cancellation still works: `cancel()` forwards to the
/// generator, whose per-chunk loop checks `Task.isCancelled`.
@MainActor
@Observable
final class GenerationCoordinator {

    /// Posted when a chapter (or the whole book) finishes generating. `userInfo` carries a
    /// `Payload` under `payloadKey` for the toast. Distinct from `BookProjectStore.didChange` (which
    /// fires on every status flip) — this fires once per *successful completion*, for the
    /// notification the user asked for.
    static let bookGenerationFinished = Notification.Name("GenerationCoordinator.bookGenerationFinished")
    static let payloadKey = "payload"

    /// What just finished, for the top-right toast. `bookId` is the Library book id so the toast can
    /// open the finished book; `wholeBookDone` distinguishes "Chapter N is ready" from "the whole
    /// book has been created".
    struct Payload: Equatable {
        var projectId: String
        var bookId: String
        var title: String
        var author: String
        var chapterTitle: String
        var wholeBookDone: Bool
    }

    /// The single generator the whole app shares. Built lazily with a client bound to the key store;
    /// the UI reads its `progress`/`phase`/`spentUSD`/`chunkIndex`/`charsDone`/… for live display.
    private(set) var generator: BookGenerator?

    /// The project + chapter currently generating (nil when idle). The sheet reads these so it shows
    /// progress on the correct chapter row even after being dismissed and re-opened.
    private(set) var activeProjectId: String?
    private(set) var activeChapterId: String?

    /// The retained generation task, owned here (NOT by the sheet) so dismissing the sheet doesn't
    /// cancel it. Replaced each generation; nil when idle.
    private var task: Task<Void, Never>?

    /// The most recent generation FAILURE, surfaced to the user as an inline banner (task 4) so a
    /// failed generation never just silently stops. Carries which project/chapter failed and the
    /// message; persists after the generator resets (it's cleared when a new generation starts, the
    /// failed chapter succeeds, or the user dismisses the banner). nil when there's nothing to show.
    struct GenerationFailure: Equatable {
        var projectId: String
        var chapterId: String
        var chapterTitle: String
        var message: String
    }
    private(set) var lastError: GenerationFailure?

    /// True while a generation is in flight — gates starting another and drives the UI's busy state.
    var isBusy: Bool { activeChapterId != nil }

    init() {}

    /// Dismiss the inline error banner (the user acknowledged it).
    func clearError() { lastError = nil }

    /// Whether `chapterId` of `projectId` is the one currently generating — so a row knows to show
    /// the live progress bound to `generator`.
    func isGenerating(projectId: String, chapterId: String) -> Bool {
        activeProjectId == projectId && activeChapterId == chapterId
    }

    /// Start generating one chapter, owned by this coordinator so it survives the sheet closing.
    ///
    /// `voices`/`library`/`projects`/`apiKeys` are the app stores the work needs (resolve the voice,
    /// reload the Library on finish, persist status, supply the key). The narrator is resolved from
    /// the project's *current* voice (task 4) — already-generated chapters kept their own voice. No-op
    /// if a generation is already running (one at a time).
    func start(projectId: String, chapterId: String,
               apiKeys: ApiKeyStore, voices: VoiceStore, backend: TTSBackendStore,
               projects: BookProjectStore, library: LibraryStore) {
        guard activeChapterId == nil else { return }   // already running (the UI also disables the button)
        guard let project = projects.project(id: projectId) else {
            // The project vanished — surface it instead of silently doing nothing (task 4).
            lastError = GenerationFailure(projectId: projectId, chapterId: chapterId,
                                          chapterTitle: "", message: "This book is no longer available.")
            return
        }
        let chapterTitle = project.chapters.first { $0.id == chapterId }?.title ?? ""
        // The CLOUD backend bills to the user's key, so a missing key would otherwise fail deep in the
        // network call with a cryptic message — catch it up front and tell the user what to do (task 4).
        // The LOCAL backend renders on the user's Mac for free, so it needs no key — skip the gate.
        if backend.backend == .cloud {
            guard apiKeys.isConfigured else {
                lastError = GenerationFailure(
                    projectId: projectId, chapterId: chapterId, chapterTitle: chapterTitle,
                    message: "Add your DashScope API key in the Create tab before generating — generation is billed to your own key.")
                return
            }
        }

        // Starting fresh: clear any stale failure banner so the UI immediately reflects "working".
        lastError = nil

        // Build a fresh generator bound to the ACTIVE backend's engine each generation, so toggling
        // cloud↔local takes effect immediately (the engine is captured at construction). Cheap to build.
        let gen = BookGenerator(client: backend.makeEngine(apiKeys: apiKeys))
        generator = gen
        activeProjectId = projectId
        activeChapterId = chapterId

        // The narrator for this generation: the project's live "upcoming" voice (task 4).
        let voice = project.effectiveVoiceId.flatMap { voices.voice(id: $0) }

        task = Task { [weak self] in
            await gen.generateChapter(
                project: project, chapterId: chapterId,
                voice: voice, defaultVoiceProviderId: apiKeys.defaultVoiceId,
                store: projects)

            guard let self else { return }
            // Refresh the Library so the generated/updated book appears (or updates) there.
            library.reload()

            // Resolve the outcome. On success → toast; on a real failure → an inline error banner so
            // the user always gets feedback (a cancellation is neither — leave the banner clear).
            switch gen.phase {
            case .done:
                self.lastError = nil
                let updated = projects.project(id: projectId)
                let wholeDone = updated?.allGenerated ?? false
                let payload = Payload(
                    projectId: projectId,
                    bookId: BookPackageWriter.libraryBookId(projectId: projectId,
                                                            title: updated?.title ?? project.title),
                    title: updated?.title ?? project.title,
                    author: updated?.author ?? project.author,
                    chapterTitle: chapterTitle,
                    wholeBookDone: wholeDone)
                NotificationCenter.default.post(
                    name: Self.bookGenerationFinished, object: nil,
                    userInfo: [Self.payloadKey: payload])
            case .failed(let message):
                self.lastError = GenerationFailure(
                    projectId: projectId, chapterId: chapterId,
                    chapterTitle: chapterTitle, message: message)
            default:
                break   // .cancelled (or any transient) → no banner, no toast
            }

            self.activeProjectId = nil
            self.activeChapterId = nil
            self.task = nil
        }
    }

    /// Cancel the in-flight generation (forwards to the generator; the current chunk's network call
    /// may still finish, but nothing partial is written). Safe to call when idle.
    func cancel() {
        generator?.cancel()
    }
}
