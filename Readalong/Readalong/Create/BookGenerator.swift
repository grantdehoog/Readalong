import Foundation
import Observation

/// Generates a book's audio + synced text, **one chapter at a time**, against the proven
/// `DashScopeClient`. The whole Phase-B pipeline lives here; the UI just drives it.
///
/// For a chosen chapter, with the chosen narrator voice:
///   1. **Chunk** the chapter text into paragraph-sized pieces (`BookChunking.paragraphChunks`),
///      each under the per-call character cap. Each chunk → one TTS call → one timed `segment`.
///   2. **Synthesize** each chunk *sequentially* via `DashScopeClient.synthesize` (paragraph-level,
///      like the Python pipeline), updating progress + a running cost after each chunk.
///   3. **Concatenate** the chunk WAVs into the chapter audio and **measure each chunk's real
///      duration from decoded samples** (`WAVTool` — never the WAV header, which DashScope can get
///      wrong). Build cumulative chapter-relative segment times from those real durations.
///   4. **Persist** via `BookPackageWriter` into the imported-books location, preserving every
///      already-generated chapter (read back from disk) so re-generating one chapter rewrites only
///      that chapter. A failure mid-chapter never corrupts the package — the manifest is rewritten
///      only after a chapter fully succeeds.
///
/// Cancelable (cooperative: checks `Task.isCancelled` between chunks and surfaces `.cancelled`).
/// `@MainActor @Observable` so the sheet can bind to `progress`/`spentUSD`/`phase` directly.
///
/// VERIFY ON DEVICE: the synthesis network calls (`DashScopeClient.synthesize`) can't run here (no
/// key, real cost) — exercise one short chapter on a real Apple TV with a real key to confirm the
/// end-to-end path: chunks → WAVs → concatenated chapter audio → synced highlighting in the reader.
/// The chunking/timing/concatenation/packaging logic IS unit-tested (see `BookGenTests`).
@MainActor
@Observable
final class BookGenerator {

    /// Where we are, for the UI.
    enum Phase: Equatable {
        case idle
        case chunking
        case synthesizing(chunk: Int, of: Int)
        case assembling
        case writing
        case done(chapterId: String)
        case failed(String)
        case cancelled
    }

    private(set) var phase: Phase = .idle
    /// 0…1 across the current chapter's chunks (synthesis dominates the time).
    private(set) var progress: Double = 0
    /// Accumulating *estimated* cost (USD, incl. the +20% markup) for the chunks synthesized so far
    /// in the current chapter — what this generation is spending, shown live.
    private(set) var spentUSD: Double = 0
    /// True while a chapter generation is in flight.
    private(set) var isGenerating = false

    // Lightweight live counters for the progress UI (task 2) — surfaced straight from the existing
    // per-chunk loop, NO extra work or polling. `chunkIndex` is 1-based once synthesis starts (0 while
    // chunking); `chunkCount` is the chapter's total chunks. `charsDone`/`charsTotal` count source
    // characters synthesized so far vs. the chapter total, so the UI can show "12,000 / 45,000 chars".
    private(set) var chunkIndex = 0
    private(set) var chunkCount = 0
    private(set) var charsDone = 0
    private(set) var charsTotal = 0
    /// The id of the chapter currently generating (nil when idle) — lets a persistent owner
    /// (`GenerationCoordinator`) and the UI know WHICH chapter this generator's live state describes,
    /// independent of any view-local tracking, so progress shows correctly after leaving + returning.
    private(set) var activeChapterId: String?
    /// The project whose chapter is generating (nil when idle), so a persistent owner can match live
    /// state to the right project across sheet dismissals.
    private(set) var activeProjectId: String?

    /// The synthesis backend — cloud (`DashScopeClient`) or local Mac (`LocalTTSClient`), behind the
    /// `TTSEngine` seam. The whole pipeline (chunking, concurrency, retries) is identical either way;
    /// only the bytes' origin differs. Chosen per generation by `GenerationCoordinator`.
    private let client: any TTSEngine
    /// Cancel handle for the in-flight generation work task (type-erased so the property type
    /// doesn't depend on the work's `Success` type). Set while a chapter is generating.
    private var cancelCurrent: (() -> Void)?

    init(client: any TTSEngine) { self.client = client }

    /// Per-call character cap for synthesis chunks (a touch under the chunking default to be safe).
    static let chunkCharCap = BookChunking.defaultMaxChars

    /// How many chunk syntheses run CONCURRENTLY. Each chunk is an independent TTS call, so doing them
    /// in parallel renders a chapter ~Nx faster than one-at-a-time. Capped to stay within DashScope's
    /// per-account request-rate limit (too many in flight → 429s the retry then has to absorb); 4 is a
    /// safe middle. A self-hosted endpoint with no such limit could raise this a lot.
    static let maxConcurrentChunks = 4

    enum GenError: LocalizedError {
        case noText, cancelled, allChunksFailed
        var errorDescription: String? {
            switch self {
            case .noText:          return "This chapter has no text to narrate."
            case .cancelled:       return "Generation was cancelled."
            case .allChunksFailed: return "No audio was produced — every chunk failed. Check your key and try again."
            }
        }
    }

    /// Cancel an in-flight generation. The current chunk's network call may still finish, but no
    /// further chunks are synthesized and nothing partial is written (the chapter stays at its prior
    /// status). Safe to call when nothing is running.
    func cancel() {
        cancelCurrent?()
    }

    /// Generate one chapter and persist the updated package. Resolves the narrator from the voice,
    /// preserves all other chapters' already-generated audio, and updates `store` with the result.
    ///
    /// `project` is the current snapshot; `chapterId` is the chapter to (re)generate; `voice` is the
    /// chosen narrator (nil → the store's default preset name). On success the chapter's status
    /// becomes `.done` with its real duration + chunk count; on failure `.failed` (retryable).
    /// Returns when the work (or cancellation/failure) is complete.
    func generateChapter(project: BookProject, chapterId: String,
                         voice: Voice?, defaultVoiceProviderId: String,
                         store: BookProjectStore) async {
        guard !isGenerating else { return }
        isGenerating = true
        phase = .chunking
        progress = 0
        spentUSD = 0
        chunkIndex = 0
        chunkCount = 0
        charsDone = 0
        activeChapterId = chapterId
        activeProjectId = project.id
        defer {
            isGenerating = false
            activeChapterId = nil
            activeProjectId = nil
        }

        // Resolve the chapter + voice.
        guard let chapter = project.chapters.first(where: { $0.id == chapterId }) else {
            phase = .failed("Chapter not found."); return
        }
        charsTotal = chapter.text.count
        let providerVoiceId = voice?.providerVoiceId ?? defaultVoiceProviderId
        let voiceModel = voice?.model               // each voice carries its own model: flash (American
                                                    // presets), voice-design (British presets), VC (clones)
        let voiceLabel = voice?.name ?? providerVoiceId
        // A designed voice carries a style directive + the instruct model; pass both so the style is
        // actually audible in the book (the client ignores `instructions` on the default flash model).
        // Presets/cloned voices have nil instructions → plain synthesis on their own model, unchanged.
        let voiceInstructions = voice?.instructions
        let chosenVoiceId = voice?.id               // recorded on the chapter so it keeps this voice

        // Mark generating in the store so the UI + persistence reflect it.
        mark(chapterId: chapterId, in: project, store: store) { $0.status = .generating }

        let work = Task { () -> Result<(Data, [BookPackageWriter.TimedSegment], Double, Int), Error> in
            do {
                let chunks = BookChunking.paragraphChunks(chapter.text, maxChars: Self.chunkCharCap)
                guard !chunks.isEmpty else { throw GenError.noText }

                await MainActor.run {
                    self.phase = .synthesizing(chunk: 0, of: chunks.count)
                    self.chunkCount = chunks.count
                }

                // Synthesize chunks CONCURRENTLY (bounded), not one-at-a-time: each chunk is an
                // independent TTS call, so a chapter renders ~Nx faster. In-flight requests are capped at
                // `maxConcurrentChunks` (DashScope rate limits). Results arrive out of order, so we drop
                // each into its index slot and reassemble in order afterward; the running progress + cost
                // update as each lands (summed counters, so order doesn't matter). A chunk's terminal
                // failure throws out of the group — cancelling the siblings — so the chapter fails exactly
                // as the old sequential loop did, just faster on the happy path.
                var wavSlots = [Data?](repeating: nil, count: chunks.count)
                var completedChars = 0
                var completedCount = 0
                try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                    var nextToSubmit = 0
                    // Prime the pool up to the concurrency cap.
                    while nextToSubmit < min(Self.maxConcurrentChunks, chunks.count) {
                        let i = nextToSubmit, text = chunks[i]
                        group.addTask {
                            (i, try await self.synthesizeChunkResiliently(
                                text: text, voice: providerVoiceId, model: voiceModel,
                                instructions: voiceInstructions))
                        }
                        nextToSubmit += 1
                    }
                    // As each finishes: record it, advance progress, and top the pool back up.
                    while let (i, wav) = try await group.next() {
                        if Task.isCancelled { group.cancelAll(); throw GenError.cancelled }
                        wavSlots[i] = wav
                        completedChars += chunks[i].count
                        completedCount += 1
                        let doneChars = completedChars, done = completedCount
                        await MainActor.run {
                            self.phase = .synthesizing(chunk: done, of: chunks.count)
                            self.chunkIndex = done
                            self.charsDone = doneChars
                            self.spentUSD = CostEstimator.withMarkup(
                                CostEstimator.estimateTTSCost(numChars: doneChars, model: voiceModel))
                            self.progress = Double(done) / Double(chunks.count) * 0.95
                        }
                        if nextToSubmit < chunks.count {
                            let j = nextToSubmit, text = chunks[j]
                            group.addTask {
                                (j, try await self.synthesizeChunkResiliently(
                                    text: text, voice: providerVoiceId, model: voiceModel,
                                    instructions: voiceInstructions))
                            }
                            nextToSubmit += 1
                        }
                    }
                }
                if Task.isCancelled { throw GenError.cancelled }
                // Reassemble in chapter order. On success every slot is filled (a failed chunk throws out
                // of the group above); guard anyway so a nil can never become a silent gap in the audio.
                let wavs = try wavSlots.map { slot -> Data in
                    guard let slot else { throw GenError.allChunksFailed }
                    return slot
                }

                await MainActor.run { self.phase = .assembling; self.progress = 0.96 }

                // Concatenate + measure REAL durations from decoded samples (not WAV headers).
                // Done off the main actor (a long chapter is many MB of PCM) so the UI never hitches.
                let assembled = try await Task.detached(priority: .userInitiated) {
                    () -> (Data, [BookPackageWriter.TimedSegment], Double) in
                    let concat = try WAVTool.concatenate(wavs)
                    let segments = BookGenerator.buildSegments(chunks: chunks, durations: concat.durations)
                    return (concat.wav, segments, concat.totalDuration)
                }.value
                return .success((assembled.0, assembled.1, assembled.2, chunks.count))
            } catch {
                return .failure(error)
            }
        }
        cancelCurrent = { work.cancel() }
        let result = await work.value
        cancelCurrent = nil

        switch result {
        case .failure(let error):
            if error is CancellationError || (error as? GenError) == .cancelled || Task.isCancelled {
                // Restore prior status (don't mark a cancelled chapter as failed).
                mark(chapterId: chapterId, in: project, store: store) {
                    $0.status = (chapter.status == .done) ? .done : .pending
                }
                phase = .cancelled
            } else {
                mark(chapterId: chapterId, in: project, store: store) { $0.status = .failed }
                phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }

        case .success(let (wav, segments, duration, chunkCount)):
            phase = .writing
            progress = 0.98
            do {
                // Disk I/O (writing the new chapter + re-reading siblings) off the main actor.
                try await Task.detached(priority: .userInitiated) {
                    try BookGenerator.persist(project: project, generatedChapterId: chapterId,
                                              wav: wav, segments: segments, duration: duration,
                                              voiceLabel: voiceLabel)
                }.value
                mark(chapterId: chapterId, in: project, store: store) {
                    $0.status = .done; $0.duration = duration; $0.chunkCount = chunkCount
                    $0.voiceId = chosenVoiceId   // remember the voice this chapter was made with (task 4)
                }
                progress = 1
                phase = .done(chapterId: chapterId)
            } catch {
                mark(chapterId: chapterId, in: project, store: store) { $0.status = .failed }
                phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// Synthesize one chunk with an extra layer of resilience ON TOP of `DashScopeClient`'s own
    /// 429/5xx/network retries. A flaky connection can still exhaust those — the user hit a request
    /// timeout (-1001) that killed a whole chapter and threw away the chunks already synthesized. So on
    /// a *transient* failure (timeout/network/HTTP) we re-issue the whole call a few more times with
    /// exponential backoff, giving a momentarily slow/overloaded server time to recover; the prior
    /// chunks' audio is held in the caller's `wavs` array and is never lost. TERMINAL errors (missing
    /// key, moderation/quota, bad voice, decode) won't improve on retry, so they fail fast. Cancellation
    /// propagates immediately.
    private func synthesizeChunkResiliently(text: String, voice: String, model: String?,
                                            instructions: String?) async throws -> Data {
        let maxAttempts = 4
        var lastError: Error = GenError.allChunksFailed
        for attempt in 0..<maxAttempts {
            if Task.isCancelled { throw GenError.cancelled }
            do {
                return try await client.synthesize(text: text, voice: voice, model: model,
                                                   instructions: instructions)
            } catch let e as DashScopeClient.DashScopeError {
                switch e {
                case .missingKey, .badEndpoint, .provider, .decode, .noVoiceId:
                    throw e                 // terminal — retrying won't help
                case .httpStatus(let code, _):
                    // Retry only throttling (429) / server faults (5xx). A 4xx like 401 (bad key) or
                    // 403 ("free tier exhausted — disable free-tier-only mode") will NEVER improve on
                    // retry, so fail fast and surface the real message immediately instead of making the
                    // user wait through pointless retries.
                    if code == 429 || (500...599).contains(code) { lastError = e } else { throw e }
                case .network, .emptyAudio:
                    lastError = e           // transient — back off and re-issue the whole call
                }
            } catch let e as LocalTTSClient.LocalTTSError {
                // Local engine: a bad URL is terminal (won't fix on retry); a network blip / 5xx / empty
                // render is transient, so back off and re-issue — the Mac may be momentarily busy or the
                // model still warming up on the first chunk.
                if e.isTerminal { throw e } else { lastError = e }
            } catch is CancellationError {
                throw GenError.cancelled
            } catch {
                lastError = error           // e.g. a URLSession timeout surfaced as a plain error
            }
            if attempt < maxAttempts - 1 {
                let secs = 2.0 * pow(2, Double(attempt))   // 2s, 4s, 8s
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            }
        }
        throw lastError
    }

    // MARK: - Timing assembly

    /// Build cumulative chapter-relative segments from each chunk's text + its **real** measured
    /// duration. Segment N spans `[offset, offset+dur)`; the displayed text is the cleaned chunk
    /// (collapsed whitespace, matching how `sync.json` text reads). One segment per chunk =
    /// paragraph-level highlighting, like the pipeline. `nonisolated` — it's pure (no actor state),
    /// so the synthesis task and tests can call it off the main actor.
    nonisolated static func buildSegments(chunks: [String],
                                          durations: [Double]) -> [BookPackageWriter.TimedSegment] {
        var segments: [BookPackageWriter.TimedSegment] = []
        var offset = 0.0
        for (i, chunk) in chunks.enumerated() {
            let dur = i < durations.count ? max(0, durations[i]) : 0
            let text = BookChunking.collapseWhitespace(chunk)
            segments.append(.init(start: offset, end: offset + dur, text: text))
            offset += dur
        }
        return segments
    }

    // MARK: - Persistence (preserving other chapters)

    /// Write the package with the freshly generated chapter swapped in and every other chapter's
    /// existing audio preserved (read back from the package folder if it was already generated).
    /// `nonisolated static` — pure of actor state (works only from its arguments), so it runs off
    /// the main actor (the disk I/O shouldn't block the UI).
    nonisolated static func persist(project: BookProject, generatedChapterId: String,
                                    wav: Data, segments: [BookPackageWriter.TimedSegment],
                                    duration: Double, voiceLabel: String) throws {
        let folder = BookPackageWriter.folderURL(projectId: project.id, title: project.title)
        // The read-along sync filenames the writer will use — computed the SAME way here so a sibling
        // chapter's existing timing file is read back from the exact name it was written under (the
        // names are `<BookSlug>_<ChapterSlug>_readalong.json`, collision-safe across the book).
        let syncNames = BookPackageWriter.syncFileNames(bookTitle: project.title,
                                                        chapterTitles: project.chapters.map { $0.title })
        let prepared: [BookPackageWriter.PreparedChapter] = project.chapters.enumerated().map { i, ch in
            if ch.id == generatedChapterId {
                return .init(title: ch.title, wav: wav, segments: segments, duration: duration)
            }
            // Preserve a previously-generated chapter by reading its files back from disk.
            if ch.status == .done,
               let (existingWav, existingSegs, existingDur) =
                    readExisting(index: i, syncName: syncNames[i], folder: folder) {
                return .init(title: ch.title, wav: existingWav, segments: existingSegs, duration: existingDur)
            }
            // Not generated (or files missing) → listed but empty.
            return .init(title: ch.title, wav: nil, segments: [], duration: 0)
        }

        try BookPackageWriter.write(
            projectId: project.id, title: project.title, author: project.author,
            model: project.modelLabel, voice: voiceLabel, chapters: prepared,
            // Re-supply the clean text so each chapter generation preserves the `<Slug>_clean.txt`
            // export (the writer skips it when nil/empty, so older projects without it are unaffected).
            cleanText: project.cleanText)
    }

    /// Read an already-written chapter's audio + sync back so a re-generation of a *different*
    /// chapter doesn't drop it. `syncName` is the chapter's read-along sync filename (from
    /// `BookPackageWriter.syncFileNames`); the audio is still `chN.wav` by index. Returns nil if either
    /// file is missing/unreadable.
    nonisolated private static func readExisting(index: Int, syncName: String, folder: URL)
        -> (Data, [BookPackageWriter.TimedSegment], Double)? {
        let audioURL = folder.appendingPathComponent("ch\(index).wav")
        let syncURL = folder.appendingPathComponent(syncName)
        guard let wav = try? Data(contentsOf: audioURL),
              let syncData = try? Data(contentsOf: syncURL),
              let obj = try? JSONSerialization.jsonObject(with: syncData) as? [String: Any] else { return nil }
        let rows = (obj["segments"] as? [[String: Any]]) ?? []
        let segs: [BookPackageWriter.TimedSegment] = rows.map {
            BookPackageWriter.TimedSegment(
                start: ($0["start"] as? Double) ?? 0,
                end: ($0["end"] as? Double) ?? 0,
                text: ($0["text"] as? String) ?? ($0["display_text"] as? String) ?? "")
        }
        let dur = (obj["duration"] as? Double) ?? (segs.last?.end ?? 0)
        guard !segs.isEmpty else { return nil }
        return (wav, segs, dur)
    }

    /// Apply a mutation to a chapter and write it through the store (keeps persistence + observers
    /// in sync). Reads the *current* project from the store so concurrent status updates compose.
    private func mark(chapterId: String, in project: BookProject, store: BookProjectStore,
                      _ mutate: (inout ProjectChapter) -> Void) {
        guard let current = store.project(id: project.id),
              var ch = current.chapters.first(where: { $0.id == chapterId }) else { return }
        mutate(&ch)
        store.setChapter(ch, inProjectId: project.id)
    }
}
