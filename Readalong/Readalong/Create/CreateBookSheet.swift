import SwiftUI

// MARK: - Create a Book (Phase B)

/// The end-to-end "Create a Book" flow, opened from the Create tab. It walks the user through:
///   1. **Source** — upload a .txt or .pdf over Wi-Fi (reuses `UploadServer` book-source mode);
///      tvOS parses it (`BookSource`: CoreGraphics CGPDFScanner for PDFs) and shows the **text-coverage warning** for
///      scanned/image-only PDFs, with proceed/cancel.
///   2. **Setup** — Title / Author, the chapter split (whole vs. detected "Chapter N" headings), and
///      the narrator (from `VoiceStore`). Creates a persisted `BookProject`.
///   3. **Chapters** — per-chapter character count + estimated cost (+20% via `CostEstimator`) and a
///      whole-book total; generate **chapter-by-chapter** with live progress + accumulating cost;
///      re-generate or retry any chapter. The book appears in the Library as chapters complete.
///   4. **Download** — hand off the finished package (audio + readalong.json) over the LAN server.
///
/// Reuses Phase A throughout (`DashScopeClient`, `VoiceStore`, `CostEstimator`, the glass
/// components). A project is resumable: re-opening it jumps straight to the Chapters stage.
struct CreateBookSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(ApiKeyStore.self) private var apiKeys
    @Environment(VoiceStore.self) private var voices
    @Environment(LibraryStore.self) private var library
    @Environment(BookProjectStore.self) private var projects
    @Environment(TTSBackendStore.self) private var backend

    /// Resume an existing project (skip straight to Chapters), or start fresh (begin at Source).
    let existingProjectId: String?

    @State private var stage: Stage
    @State private var projectId: String?

    // Source stage
    @State private var server = UploadServer()
    @State private var parsed: BookSource.Parsed?
    @State private var parseError: String?
    /// True while a freshly-received upload is being parsed off the main thread (task 1 loading state).
    @State private var isParsing = false
    /// True while the on-device LLM is repairing the extracted text (`LocalTextCleaner`, local backend
    /// only). A DISTINCT loading state from `isParsing` because cleaning a real book can take a while —
    /// the user must see it's working, not assume the app has stalled.
    @State private var isCleaning = false
    /// A small, NON-blocking note shown when cleaning didn't run (cleaner unreachable / errored / timed
    /// out), so the user knows generation will proceed on the raw extracted text. Never an error — the
    /// flow always continues.
    @State private var cleanNote: String?
    /// The cleaned full book text, kept so the Download stage can export it as a `<Slug>_clean.txt`
    /// file. nil when cleaning didn't run (the raw text is then the only thing to generate from, and the
    /// package's plain-text export is skipped — the audio/sync still ship).
    @State private var cleanedFullText: String?
    /// The leading boilerplate the cleaner stripped (Gutenberg headers, a title page…), kept for
    /// reference/debugging. "" when nothing was removed; nil when cleaning didn't run.
    @State private var removedFrontmatter: String?

    // Setup stage
    @State private var title = ""
    @State private var author = ""
    /// Default to chapter-split; flipped to `.whole` only if no headings are found after parsing.
    @State private var splitMode: BookChunking.SplitMode = .headings
    @State private var selectedVoiceId: String?
    /// Whether we've already auto-filled title/author from the parsed text once (so we never clobber
    /// the user's edits on a recompute).
    @State private var didPrefillMetadata = false

    // Setup-stage heavy computation (chapter split + chunk counts + cost/time), done off the main
    // thread and cached so the view body never blocks. `nil` until first computed.
    @State private var setup: SetupComputation?
    /// True while `setup` is being (re)computed — drives the "Finding chapters… / Estimating…" state.
    @State private var isComputingSetup = false
    /// True while the project is being built (the chapter split for a big book runs off the main
    /// thread — task 4) so the Create button shows a working state and never appears frozen.
    @State private var isCreating = false
    /// A user-visible error if creating the project fails (e.g. the split produced no chapters) so
    /// pressing Create always gives feedback instead of doing nothing (task 4).
    @State private var createError: String?

    enum Stage { case source, setup, chapters, download }

    // MARK: - Action-bar placement
    //
    // The Continue / Cancel / Done row is a PINNED bottom bar that is part of the layout — not the last
    // element inside the scroll (which forced the user to scroll to reach Cancel/Continue — "you can't
    // see them at the edge of the screen until you scroll down"), and not a floating overlay (which would
    // cover the cards beneath it). The body is `VStack(spacing: 0) { <stage scroll fills the space>;
    // <action bar> }`: the scroll content shrinks to leave room for the bar, so the bar is always visible
    // without scrolling AND never overlaps the content above it. Each stage's scroll just has normal
    // bottom breathing room — the action row lives once, here in the parent, not inside every stage.

    /// Bottom padding below each stage's own scroll content (normal breathing room above the pinned bar).
    static let scrollBottomPadding: CGFloat = 40

    init(existingProjectId: String? = nil) {
        self.existingProjectId = existingProjectId
        _projectId = State(initialValue: existingProjectId)
        _stage = State(initialValue: existingProjectId == nil ? .source : .chapters)
    }

    var body: some View {
        ZStack {
            BackgroundBlooms()
            // The stage content fills the available space and the action bar is PINNED beneath it, so
            // Cancel/Continue/Done are visible without scrolling and the bar never overlaps the cards.
            VStack(spacing: 0) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                actionBar
            }
        }
        .onExitCommand { dismiss() }
        .onAppear {
            if existingProjectId == nil { server.startBookSourceMode() }
        }
        .onDisappear { server.stop() }
        // A source arriving over Wi-Fi gets parsed (text + coverage warning) off the main thread,
        // with a visible loading state (task 1) so the user knows we're reading the book.
        .onChange(of: server.receivedSource) { _, src in
            if let src { Task { await parseSource(src) } }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch stage {
        case .source:    SourceStageView(server: server, parsed: parsed, parseError: parseError,
                                         isParsing: isParsing, isCleaning: isCleaning, cleanNote: cleanNote)
        case .setup:     setupStage
        case .chapters:  chaptersStage
        case .download:  downloadStage
        }
    }

    // MARK: - Action bar (stage-aware, pinned at the bottom)
    //
    // The primary forward action and Cancel live TOGETHER at the bottom of the screen — a single row,
    // like a normal dialog — so the navigation never feels split between an in-card button and a
    // separate footer (the user reported that as "weird"). Per stage:
    //   • source:    once a valid source is parsed, [Continue ▸] (primary) + [Cancel]. Before that,
    //                just [Cancel] (there's nothing to continue to yet).
    //   • setup:     [Cancel] only — the stage's own "Create book…" button is its primary action and
    //                lives with the estimate it depends on; pairing Cancel keeps the exit reachable.
    //   • chapters / download: [Done] only — generation is the work; there's nothing to "continue" to.

    /// The PINNED bottom action bar — visible without scrolling for every stage. A subtle background +
    /// hairline top edge let any scroll content passing just above it read cleanly (the cards never
    /// overlap it because it's part of the `VStack`, not an overlay). The bottom padding clears the tvOS
    /// safe area (~60pt) so the buttons aren't jammed against the screen edge. Right-aligned, with the
    /// primary action last so focus naturally lands there.
    @ViewBuilder
    private var actionBar: some View {
        HStack(spacing: 20) {
            Spacer(minLength: 0)
            footerActions
        }
        .padding(.horizontal, Layout.edgeH)
        .padding(.top, 22)
        .padding(.bottom, 60)
        .frame(maxWidth: .infinity)
        .background(scheme.panelFill.opacity(0.92))
        .overlay(alignment: .top) {
            Rectangle().fill(scheme.hairline).frame(height: 1)
        }
        .focusSection()
    }

    /// The buttons in the bottom action row for the current stage. Continue is the PRIMARY (prominent)
    /// action and is placed last so it's the natural focus target on the right.
    @ViewBuilder
    private var footerActions: some View {
        switch stage {
        case .source:
            // Cancel first, then the primary Continue on the right (focus lands on the primary).
            Button("Cancel") { dismiss() }
                .buttonStyle(.bordered).tint(Brand.accent)
                .font(.system(size: 26, weight: .semibold))
            if let parsed {
                Button {
                    advanceToSetup()
                } label: {
                    Label(parsed.coverage.isBlockingLevel ? "Continue anyway" : "Continue",
                          systemImage: "arrow.right.circle.fill")
                }
                .buttonStyle(.glassProminent).tint(Brand.accent)
                .font(.system(size: 26, weight: .semibold))
            }
        case .setup:
            Button("Cancel") { dismiss() }
                .buttonStyle(.glassProminent).tint(Brand.accent)
                .font(.system(size: 26, weight: .semibold))
        case .chapters, .download:
            Button("Done") { dismiss() }
                .buttonStyle(.glassProminent).tint(Brand.accent)
                .font(.system(size: 26, weight: .semibold))
        }
    }

    // MARK: - Setup stage

    private var setupStage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                SheetHeader(title: "Set up your book",
                            subtitle: "Name it, choose how it splits into chapters, and pick a narrator.")

                if let parsed { coverageBanner(parsed) }

                // Title / Author. Auto-filled best-effort from the upload (task 4); always editable.
                card(title: "Title & author", icon: "textformat") {
                    VStack(alignment: .leading, spacing: 14) {
                        SecureishField(placeholder: "Book title", text: $title)
                        SecureishField(placeholder: "Author", text: $author)
                        if author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Author is optional — we couldn't find one in the file. Add it if you like.")
                                .font(.system(size: 17)).foregroundStyle(.secondary)
                        }
                    }
                }

                // Chapter split — the choice the user got confused by, now spelled out (task 3) with
                // the detected count and a per-option caption, plus a live preview (task 2).
                chapterSplitCard

                // Narrator
                NarratorPickerCard(selectedVoiceId: $selectedVoiceId)

                // Resulting-chapters + cost/time estimate + Create button.
                estimateCard
            }
            .frame(maxWidth: 1100, alignment: .leading).frame(maxWidth: .infinity)
            .padding(.horizontal, Layout.edgeH).padding(.top, 44).padding(.bottom, Self.scrollBottomPadding)
        }
        // Recompute the split/estimates off the main thread whenever the inputs change (task 1+2).
        .task(id: setupRecomputeKey) { await recomputeSetup() }
    }

    /// The split-mode chooser: blunt labels (with the detected count baked into the recommended one),
    /// a caption per option, the detected-headings summary, and the scrollable chapter PREVIEW.
    private var chapterSplitCard: some View {
        card(title: "Chapters", icon: "list.bullet.indent") {
            VStack(alignment: .leading, spacing: 14) {
                let detected = setup?.detectedCount ?? 0
                FlowChips(items: BookChunking.SplitMode.allCases.map { ModeItem(mode: $0) },
                          isSelected: { $0.mode == splitMode },
                          onTap: { splitMode = $0.mode },
                          label: { item in
                              // "Split into chapters (detected 12)" / "One single chapter (whole upload)".
                              item.mode == .headings && detected > 0
                                  ? "\(item.mode.label) (detected \(detected))"
                                  : item.mode.label
                          })
                // The plain-language consequence of the CURRENT choice — front and center.
                Text(splitMode.caption)
                    .font(.system(size: 19, weight: .medium)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                detectionSummary(detected: detected)

                // The detected-chapter preview list (only meaningful for the chapter-split option).
                if splitMode == .headings { chapterPreviewList }
            }
        }
    }

    /// One-line summary of what detection found, so "0/1 chapters" is stated clearly (task 2).
    @ViewBuilder
    private func detectionSummary(detected: Int) -> some View {
        if isComputingSetup && setup == nil {
            loadingRow("Finding chapters…")
        } else if detected == 0 {
            Label("No chapter headings detected. It'll generate as a single chapter — or add “Chapter 1”, “Chapter 2”… lines to your text and re-upload to split it.",
                  systemImage: "exclamationmark.circle")
                .font(.system(size: 18)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Label("\(detected) chapter heading\(detected == 1 ? "" : "s") detected.",
                  systemImage: "checkmark.circle")
                .font(.system(size: 18, weight: .medium)).foregroundStyle(Brand.accent)
        }
    }

    /// A scrollable preview of the detected chapter titles (first ~12, then "…") so the user can
    /// judge the split BEFORE generating (task 2).
    @ViewBuilder
    private var chapterPreviewList: some View {
        if let setup, !setup.previewTitles.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("PREVIEW — \(setup.chapterCount) chapter\(setup.chapterCount == 1 ? "" : "s")")
                    .font(.system(size: 15, weight: .bold)).tracking(1.2).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(setup.previewTitles.enumerated()), id: \.offset) { idx, t in
                            HStack(spacing: 12) {
                                Text("\(idx + 1)").font(.system(size: 17, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                                Text(verbatim: t).font(.system(size: 19)).foregroundStyle(.primary)
                                    .lineLimit(1).truncationMode(.tail)
                                Spacer(minLength: 0)
                            }
                        }
                        if setup.chapterCount > setup.previewTitles.count {
                            Text("… and \(setup.chapterCount - setup.previewTitles.count) more")
                                .font(.system(size: 18)).foregroundStyle(.secondary)
                                .padding(.leading, 46)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 320)
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
            .background(scheme.controlFill, in: .rect(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(scheme.hairline, lineWidth: 1))
            .focusSection()
        }
    }

    /// The chapter count + whole-book COST and TIME estimate (tasks 2+5), with the Create button.
    private var estimateCard: some View {
        card(title: "Estimate", icon: "doc.text.magnifyingglass") {
            VStack(alignment: .leading, spacing: 12) {
                if let setup {
                    HStack {
                        Label("\(setup.chapterCount) chapter\(setup.chapterCount == 1 ? "" : "s")", systemImage: "book.closed")
                            .font(.system(size: 22, weight: .semibold)).foregroundStyle(.primary)
                        Spacer()
                        Text("\(setup.totalChars.formattedGrouped) characters")
                            .font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary)
                    }
                    // Cost AND approximate time, side by side (task 5). Local generation is free, so
                    // show that in place of the cloud price.
                    HStack(spacing: 28) {
                        if backend.isLocal {
                            estimateStat("Free", "on your Mac")
                        } else {
                            estimateStat("≈ \(CostEstimator.formatUSD(setup.totalCostUSD))", "whole book (incl. 20%)")
                        }
                        estimateStat(setup.totalTimeString, "approx. time")
                    }
                    Text(backend.isLocal
                         ? "You generate chapter-by-chapter on your Mac — free, with nothing billed. Time is approximate and depends on chunk sizes and your Mac."
                         : "You generate chapter-by-chapter and only pay for what you generate. Time is approximate and depends on chunk sizes and your connection.")
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    loadingRow("Estimating…")
                }

                Button {
                    Task { await createProjectAndAdvance() }
                } label: {
                    HStack(spacing: 12) {
                        if isCreating { ProgressView().tint(Brand.onAccent) }
                        Label(isCreating ? "Preparing your book…" : "Create book & choose chapters to generate",
                              systemImage: "arrow.right.circle.fill")
                    }
                }
                .buttonStyle(.glassProminent).tint(Brand.accent)
                .font(.system(size: 24, weight: .semibold))
                .disabled(!canCreate)
                .padding(.top, 6)
                if isCreating {
                    Text("Splitting the book into chapters — this is quick.")
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                } else if let createError {
                    WarningNote(verbatim: createError)
                } else if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Add a title to continue.").font(.system(size: 18)).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Whether the Create button is enabled: a title, a finished computation, ≥1 chapter, and not
    /// already building the project (task 4).
    private var canCreate: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isComputingSetup
            && !isCreating
            && (setup?.chapterCount ?? 0) > 0
    }

    private func estimateStat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 26, weight: .bold)).foregroundStyle(.primary)
            Text(label).font(.system(size: 16)).foregroundStyle(.secondary)
        }
    }

    /// A small spinner + label row, reused for the in-setup loading states (task 1).
    private func loadingRow(_ text: String) -> some View {
        HStack(spacing: 14) {
            ProgressView().tint(Brand.accent)
            Text(text).font(.system(size: 19, weight: .medium)).foregroundStyle(.secondary)
        }
    }

    // MARK: - Chapters stage

    private var chaptersStage: some View {
        Group {
            if let pid = projectId, let project = projects.project(id: pid) {
                ChaptersStageView(projectId: pid,
                                  selectedVoiceId: project.voiceId ?? selectedVoiceId,
                                  onDownload: { stage = .download })
            } else {
                // The project vanished (deleted elsewhere) — bail gracefully.
                VStack(spacing: 16) {
                    Text("This book is no longer available.")
                        .font(.system(size: 28, weight: .semibold)).foregroundStyle(.primary)
                    Button("Close") { dismiss() }.buttonStyle(.glassProminent).tint(Brand.accent)
                }
            }
        }
    }

    // MARK: - Download stage

    private var downloadStage: some View {
        Group {
            if let pid = projectId, let project = projects.project(id: pid) {
                BookDownloadView(project: project)
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
    }

    // MARK: - Setup computation (off-main, cached)

    /// Everything the Setup stage shows that's derived from the text + split choice. Computed off the
    /// main thread (parsing a book + chunking every chapter for the cost/time estimate is non-trivial)
    /// so the view body never blocks. Recomputed when `parsed`, `splitMode`, or `title` change.
    struct SetupComputation: Equatable {
        var detectedCount: Int          // headings detected in the text (independent of split mode)
        var chapterCount: Int           // chapters the CURRENT split would produce
        var previewTitles: [String]     // first ~N chapter titles for the preview list
        var totalChars: Int
        var totalCostUSD: Double
        var totalTimeString: String     // "≈ 6–8 min"
    }

    /// How many chapter titles to show in the preview before "… and N more".
    private static let previewTitleLimit = 12

    /// A change key that triggers `recomputeSetup`. Title only matters for the `.whole` chapter title.
    private var setupRecomputeKey: String {
        "\(parsed?.charCount ?? 0)|\(splitMode.rawValue)|\(title.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// Recompute the split + estimates off the main thread, then publish. Shows the loading state
    /// while running (task 1). No-op without parsed text.
    @MainActor
    private func recomputeSetup() async {
        guard let parsed else { setup = nil; return }
        isComputingSetup = true
        let startKey = setupRecomputeKey
        let text = parsed.text
        let mode = splitMode
        let wholeTitle = title.isEmpty ? "Book" : title
        let limit = Self.previewTitleLimit

        let computed = await Task.detached(priority: .userInitiated) { () -> SetupComputation in
            let detected = BookChunking.chapterHeadingCount(in: text)
            let chapters = BookChunking.splitIntoChapters(text, mode: mode, wholeTitle: wholeTitle)
            let totalChars = chapters.reduce(0) { $0 + $1.chars }
            let cost = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: totalChars))
            let time = BookTimeEstimator.friendlyString(
                BookTimeEstimator.estimate(forChapterTexts: chapters.map { $0.text }))
            return SetupComputation(
                detectedCount: detected,
                chapterCount: chapters.count,
                previewTitles: chapters.prefix(limit).map { $0.title },
                totalChars: totalChars,
                totalCostUSD: cost,
                totalTimeString: time)
        }.value

        // Ignore a stale result if the inputs changed while we were computing (a newer .task(id:)
        // will have superseded this one; `.task(id:)` also cancels the prior task on key change).
        guard setupRecomputeKey == startKey else { return }
        setup = computed
        isComputingSetup = false
    }

    // MARK: - Actions

    /// Parse a received upload off the main thread, with the loading state visible (task 1), then —
    /// ONLY on the local backend — repair the extracted text with the on-device LLM (`LocalTextCleaner`)
    /// so chapters/chunks/sync/audio all use clean text, and finally auto-fill title/author (task 4) and
    /// default the split mode.
    ///
    /// Cleaning happens RIGHT AFTER a successful parse and BEFORE the chapter split, replacing `parsed`'s
    /// text with the cleaned narrative. It's best-effort and never blocking: if the cleaner is
    /// unreachable / errors / times out we keep the raw parsed text (today's behavior) and leave a small
    /// non-blocking note. The cloud path has no local cleaner, so it's skipped entirely there.
    @MainActor
    private func parseSource(_ src: UploadServer.ReceivedSource) async {
        parseError = nil
        parsed = nil
        setup = nil
        cleanNote = nil
        cleanedFullText = nil
        removedFrontmatter = nil
        // Re-derive Title/Author for THIS upload. A user can send a different file while still on the
        // Source stage (the uploader stays live until `advanceToSetup`, where it's stopped — so this
        // only ever runs there), and Title/Author aren't shown/editable until the Setup stage. So the
        // current title/author can only be values auto-filled from a PREVIOUS file; clearing them and
        // resetting the once-guard lets `prefillMetadata` fill from the new file instead of leaving the
        // old file's title stuck (the `if title.isEmpty` guards in `prefillMetadata` would otherwise
        // never overwrite). This makes "runs once per upload" actually true per upload.
        didPrefillMetadata = false
        title = ""
        author = ""
        isParsing = true
        defer { isParsing = false }

        let data = src.data
        let name = src.name
        let result: Result<BookSource.Parsed, Error> = await Task.detached(priority: .userInitiated) {
            do { return .success(try BookSource.parse(data: data, fileName: name)) }
            catch { return .failure(error) }
        }.value

        switch result {
        case .success(let parsedResult):
            // Clean the freshly-extracted text on-device BEFORE anything downstream sees it (local
            // backend only). On success this returns a parsed copy whose `.text` is the clean narrative
            // plus the LLM's title/author; on any failure it returns the raw parse unchanged.
            let (finalParsed, llmTitle, llmAuthor) = await cleanIfLocal(parsedResult)
            parsed = finalParsed
            // Default to chapter-split when headings exist, else fall back to the whole-upload option
            // (so the user starts on the right choice — task 3's default). Run against the FINAL text so
            // the split sees the cleaned (de-garbled) chapter headings.
            splitMode = BookChunking.detectsChapters(in: finalParsed.text) ? .headings : .whole
            prefillMetadata(from: finalParsed, fileName: name, llmTitle: llmTitle, llmAuthor: llmAuthor)
        case .failure(let error):
            parsed = nil
            parseError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Repair the extracted text with the on-device LLM when the local backend is active, returning the
    /// `Parsed` to use downstream plus any title/author the LLM lifted out. The cloud backend has no
    /// local cleaner, so it's returned unchanged with no LLM metadata.
    ///
    /// **Graceful fallback (the load-bearing contract):** cleaning is purely additive — any failure
    /// (server unreachable, error, timeout, too-large) is swallowed into a small non-blocking
    /// `cleanNote` and the RAW parse is returned, exactly matching the pre-cleaning behavior so the user
    /// is never blocked from proceeding. On success it swaps in the clean text, keeps a sensible page
    /// count + an `.ok` coverage (clean narrative always has plenty of real text), and stashes the clean
    /// full text + removed frontmatter for the Download stage's export.
    ///
    /// NOTE: this cleans the WHOLE book in one `/v1/clean` call ("fix the text first"). Per-chapter
    /// cleaning for very long books is a possible future optimization, not built here.
    @MainActor
    private func cleanIfLocal(_ raw: BookSource.Parsed)
        async -> (BookSource.Parsed, title: String?, author: String?) {
        guard backend.isLocal else { return (raw, nil, nil) }
        // Nothing to clean if extraction found (almost) no text — keep the raw parse + its warning so the
        // coverage banner still steers the user, and skip the round-trip.
        guard !BookSource.isGarbledOrEmpty(raw.text) else { return (raw, nil, nil) }

        isCleaning = true
        defer { isCleaning = false }

        do {
            let cleaned = try await backend.makeTextCleaner().clean(text: raw.text)
            // Swap the clean narrative in for everything downstream. Keep the original page count (it's
            // a property of the source PDF, unchanged by cleaning) and force `.ok` coverage — the LLM
            // returns real, narratable prose, so the scanned/garbled warning no longer applies.
            let finalParsed = BookSource.Parsed(text: cleaned.text, pageCount: raw.pageCount, coverage: .ok)
            cleanedFullText = cleaned.text
            removedFrontmatter = cleaned.removedFrontmatter
            return (finalParsed, cleaned.title, cleaned.author)
        } catch {
            // Never block on a cleaning failure: fall back to the raw parsed text (today's behavior) and
            // leave a calm, non-scary note so the user knows generation will proceed on the raw text.
            cleanNote = "Couldn't reach the on-device text cleaner — using the raw extracted text. Generation will still work."
            return (raw, nil, nil)
        }
    }

    /// Best-effort auto-fill of Title and Author (task 4). When the on-device cleaner read a confident
    /// title/author off the front matter, those WIN (the LLM sees the whole, de-garbled front matter and
    /// is far more reliable than the regex heuristics) — but only when non-empty AND the user hasn't
    /// already typed their own. Otherwise it falls back to the in-text heuristic, then the cleaned-up
    /// uploaded FILE NAME (the dependable path when extraction garbles the title page), then a generic
    /// default. Author is left blank when nothing is found. Never clobbers a value the user has typed,
    /// and runs once per upload.
    private func prefillMetadata(from parsed: BookSource.Parsed, fileName: String,
                                 llmTitle: String? = nil, llmAuthor: String? = nil) {
        guard !didPrefillMetadata else { return }
        didPrefillMetadata = true
        // Both fields defer to the pure resolvers (unit-tested), which encode the LLM-wins-then-heuristic
        // precedence. Only fill a field the user hasn't already typed into.
        if title.isEmpty {
            title = BookSource.resolveTitle(llmTitle: llmTitle, text: parsed.text, fileName: fileName)
        }
        if author.isEmpty, let found = BookSource.resolveAuthor(llmAuthor: llmAuthor, text: parsed.text) {
            author = found
        }
    }

    /// Source stage's "continue" — only enabled once we have parsed text; moves to Setup.
    private func advanceToSetup() {
        guard parsed != nil else { return }
        server.stop()                 // done receiving; free the listener
        stage = .setup
    }

    /// Build the project from the chosen settings and move to the Chapters stage. The chapter split
    /// (which scans the WHOLE book text — non-trivial for a 1.2 MB novel) runs OFF the main thread
    /// with a visible working state, so pressing Create never freezes the UI (task 4). Any failure
    /// (no parsed text, an empty split) surfaces a clear message instead of doing nothing, and on
    /// success we reliably advance to the Chapters screen.
    @MainActor
    private func createProjectAndAdvance() async {
        guard !isCreating else { return }
        guard let parsed else { createError = "No book text is loaded. Send a file again."; return }
        createError = nil
        isCreating = true
        defer { isCreating = false }

        let text = parsed.text
        let mode = splitMode
        let wholeTitle = title.isEmpty ? "Book" : title

        // Heavy work (splitting the full text into chapters) off the main actor so the UI stays live.
        let projectChapters = await Task.detached(priority: .userInitiated) { () -> [ProjectChapter] in
            BookChunking.splitIntoChapters(text, mode: mode, wholeTitle: wholeTitle)
                .map { ProjectChapter(title: $0.title, text: $0.text) }
        }.value

        guard !projectChapters.isEmpty else {
            createError = "Couldn't split this into chapters. Try the single-chapter option, or send a different file."
            return
        }

        let voice = selectedVoiceId.flatMap { voices.voice(id: $0) }
        let project = BookProject(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            author: author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Unknown" : author.trimmingCharacters(in: .whitespacesAndNewlines),
            voiceId: selectedVoiceId,
            chapters: projectChapters,
            modelLabel: modelLabel(for: voice),
            // The cleaned full book text, carried so the package exports a `<Slug>_clean.txt` the user
            // can download. nil when cleaning didn't run (cloud, or the cleaner was unreachable) — the
            // export is then simply skipped.
            cleanText: cleanedFullText)
        projects.add(project)               // file-backed now (task 1) — no oversized UserDefaults write
        projectId = project.id
        // Write the package folder now (manifest + the clean-text export) so the file exists even before
        // any chapter is generated — the Download stage serves whatever is in the folder. Best-effort:
        // a write hiccup here doesn't block creation (generation rewrites the package anyway).
        writeInitialPackage(for: project, voice: voice)
        stage = .chapters
    }

    /// Write the project's package folder at creation time so the clean-text export (and a manifest
    /// listing every chapter's title/order) exists immediately — before any chapter is generated.
    /// Generation later rewrites the package with audio/sync, preserving this clean-text file. Pure
    /// best-effort: any failure is ignored (the package is rewritten on the first generate, and the
    /// download view simply shows whatever files are present).
    @MainActor
    private func writeInitialPackage(for project: BookProject, voice: Voice?) {
        let prepared = project.chapters.map {
            BookPackageWriter.PreparedChapter(title: $0.title, wav: nil, segments: [], duration: 0)
        }
        try? BookPackageWriter.write(
            projectId: project.id, title: project.title, author: project.author,
            model: project.modelLabel, voice: voice?.name ?? "Narrator",
            chapters: prepared, cleanText: project.cleanText)
    }

    /// Display model label recorded in the package metadata.
    private func modelLabel(for voice: Voice?) -> String {
        if let voice, voice.kind == .cloned {
            return "Qwen3-TTS Voice Clone (cloud)"
        }
        return "Qwen3-TTS Flash (cloud)"
    }

    // MARK: - Shared bits

    private func coverageBanner(_ parsed: BookSource.Parsed) -> some View {
        Group {
            if let warning = parsed.coverage.warning {
                WarningNote(verbatim: warning)
                    .padding(.horizontal, 26).padding(.vertical, 18)
                    .background(scheme.controlFill, in: .rect(cornerRadius: 22))
                    .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(scheme.hairline, lineWidth: 1))
            }
        }
    }

    @ViewBuilder
    private func card<Content: View>(title: LocalizedStringKey, icon: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: icon)
                .font(.system(size: 26, weight: .semibold)).foregroundStyle(.primary)
            content()
        }
        .padding(.horizontal, 30).padding(.vertical, 22)
        .background(scheme.panelFill, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
    }
}

/// Wraps a `SplitMode` so it's `Identifiable` for `FlowChips`.
private struct ModeItem: Identifiable {
    let mode: BookChunking.SplitMode
    var id: String { mode.id }
}

// MARK: - Narrator picker

/// Picks the narrator voice from `VoiceStore` for a book. Lists every saved voice (presets +
/// designed + cloned) as chips; the selected one's `providerVoiceId` + `model` drive synthesis.
struct NarratorPickerCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(VoiceStore.self) private var voices
    @Environment(ApiKeyStore.self) private var apiKeys
    @Binding var selectedVoiceId: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Narrator", systemImage: "person.wave.2.fill")
                .font(.system(size: 26, weight: .semibold)).foregroundStyle(.primary)
            FlowChips(items: voices.voices,
                      isSelected: { $0.id == effectiveSelection },
                      onTap: { selectedVoiceId = $0.id },
                      label: { "\($0.name) · \($0.kind.label)" })
            Text("Generation uses your own DashScope key. Cloned voices narrate on their voice-clone model; some presets and designed voices use a style-aware model for audiobook delivery; Jennifer and Ryan use the standard model.")
                .font(.system(size: 19)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 30).padding(.vertical, 22)
        .background(scheme.panelFill, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
        .onAppear {
            // Default to the configured default voice (matched by providerVoiceId) if none chosen.
            if selectedVoiceId == nil {
                selectedVoiceId = voices.voices.first { $0.providerVoiceId == apiKeys.defaultVoiceId }?.id
                    ?? voices.voices.first?.id
            }
        }
    }

    private var effectiveSelection: String? {
        selectedVoiceId ?? voices.voices.first { $0.providerVoiceId == apiKeys.defaultVoiceId }?.id
    }
}

// MARK: - Int formatting helper

extension Int {
    /// Grouped thousands ("12,345"), for character counts. Locale-aware via NumberFormatter.
    var formattedGrouped: String {
        let f = NumberFormatter(); f.numberStyle = .decimal
        return f.string(from: NSNumber(value: self)) ?? String(self)
    }
}
