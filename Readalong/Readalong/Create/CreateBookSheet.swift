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

    // MARK: - Footer geometry (the single source of truth for "how much room the floating action row needs")
    //
    // The Continue / Cancel / Done row is an OVERLAY pinned to the bottom of the ZStack (see `footer`),
    // floating ON TOP of each stage's scrollable content. Because the ZStack ignores the safe area, the
    // row is laid out against the physical screen bottom, INSIDE the tvOS overscan zone (`Layout.edgeV`,
    // ≈60pt). For the row never to overlap or crowd the content beneath it, every stage's ScrollView has
    // to reserve at least the row's full footprint as bottom padding — these constants make that
    // relationship explicit and identical across all four stages instead of a guessed magic number.
    //
    // The previous value (130) was *smaller* than the row's actual footprint, so when a stage was
    // scrolled to the bottom its last element — the Setup stage's focusable "Create book…" button, the
    // Source/Download stages' status line + QR, the Chapters stage's "Download…" button — slid directly
    // under the floating Cancel/primary row and overlapped it (and, for the focusable button, put two
    // focus targets in the same place, which also broke focus). The clearance below fixes that for good.

    /// How far the footer's action row is lifted off the physical screen bottom (the `.padding(.bottom,)`
    /// applied to the row in `footer`). Sits within the ≈60pt tvOS overscan zone.
    static let footerBottomInset: CGFloat = 40

    /// Approximate rendered height of the size-26 glass/bordered buttons in the action row, on tvOS.
    static let footerButtonHeight: CGFloat = 64

    /// The bottom padding EVERY stage's scroll content must reserve so nothing ever slides under the
    /// floating footer. = lift off the bottom (40) + button height (≈64) + a comfortable breathing gap
    /// (≈96) so the last card/button/QR clears the buttons with obvious separation, not a hairline.
    /// Applied uniformly to the source/setup/chapters/download stages.
    static let footerClearance: CGFloat = footerBottomInset + footerButtonHeight + 96   // = 200

    init(existingProjectId: String? = nil) {
        self.existingProjectId = existingProjectId
        _projectId = State(initialValue: existingProjectId)
        _stage = State(initialValue: existingProjectId == nil ? .source : .chapters)
    }

    var body: some View {
        ZStack {
            BackgroundBlooms()
            content
            footer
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
                                         isParsing: isParsing)
        case .setup:     setupStage
        case .chapters:  chaptersStage
        case .download:  downloadStage
        }
    }

    // MARK: - Footer (stage-aware action row)
    //
    // The primary forward action and Cancel live TOGETHER at the bottom of the screen — a single row,
    // like a normal dialog — so the navigation never feels split between an in-card button and a
    // separate footer (the user reported that as "weird"). Per stage:
    //   • source:    once a valid source is parsed, [Continue ▸] (primary) + [Cancel]. Before that,
    //                just [Cancel] (there's nothing to continue to yet).
    //   • setup:     [Cancel] only — the stage's own "Create book…" button is its primary action and
    //                lives with the estimate it depends on; pairing Cancel keeps the exit reachable.
    //   • chapters / download: [Done] only — generation is the work; there's nothing to "continue" to.

    private var footer: some View {
        VStack {
            Spacer()
            HStack(spacing: 20) {
                Spacer()
                footerActions
            }
            // A soft bottom-to-top fade behind the row, so on a long stage any content scrolling beneath
            // the floating buttons fades out cleanly instead of butting up against them. Stays within the
            // reserved clearance band (`footerClearance`), so it never sits over live content — the
            // content already stops short of here — it only dresses the gap. Non-interactive.
            .padding(.horizontal, Layout.edgeH).padding(.bottom, Self.footerBottomInset)
            .padding(.top, 28)
            .background(
                LinearGradient(colors: [footerScrimColor.opacity(0), footerScrimColor],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
            )
        }
    }

    /// The scrim color the footer fades INTO at the bottom — matched to the bottom-trailing stop of
    /// `BackgroundBlooms`' base gradient so the fade reads as the background itself reasserting under the
    /// buttons (not a grey bar). Opacity is animated in the gradient above (transparent at the top edge).
    private var footerScrimColor: Color {
        scheme.isDark ? Color(hex: 0x07080B) : Color(hex: 0xD0DEEC)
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
            // Reserve the footer's full footprint so the "Create book…" button + its helper text (the
            // last content here, and FOCUSABLE) always clear the floating Cancel row — no overlap, and
            // never two focus targets in the same spot.
            .padding(.horizontal, Layout.edgeH).padding(.top, 44).padding(.bottom, Self.footerClearance)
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
                    // Cost AND approximate time, side by side (task 5).
                    HStack(spacing: 28) {
                        estimateStat("≈ \(CostEstimator.formatUSD(setup.totalCostUSD))", "whole book (incl. 20%)")
                        estimateStat(setup.totalTimeString, "approx. time")
                    }
                    Text("You generate chapter-by-chapter and only pay for what you generate. Time is approximate and depends on chunk sizes and your connection.")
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

    /// Parse a received upload off the main thread, with the loading state visible (task 1), then
    /// auto-fill title/author (task 4) and default the split mode.
    @MainActor
    private func parseSource(_ src: UploadServer.ReceivedSource) async {
        parseError = nil
        parsed = nil
        setup = nil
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
            parsed = parsedResult
            // Default to chapter-split when headings exist, else fall back to the whole-upload option
            // (so the user starts on the right choice — task 3's default).
            splitMode = BookChunking.detectsChapters(in: parsedResult.text) ? .headings : .whole
            prefillMetadata(from: parsedResult, fileName: name)
        case .failure(let error):
            parsed = nil
            parseError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Best-effort auto-fill of Title and Author from the parsed text (task 4). Title falls back to the
    /// cleaned-up uploaded FILE NAME — the dependable path when the in-text heuristic can't find a
    /// confident title (e.g. a garbled scanned-PDF front matter). Author is left blank when nothing is
    /// found. Never clobbers a value the user has already typed, and runs once per upload.
    private func prefillMetadata(from parsed: BookSource.Parsed, fileName: String) {
        guard !didPrefillMetadata else { return }
        didPrefillMetadata = true
        if title.isEmpty {
            // Prefer a confident title detected in the content; else derive one from the filename (the
            // reliable fallback). Both can fail (an unnamed/blank source) → a generic default.
            title = BookSource.guessTitle(fromText: parsed.text)
                ?? BookSource.titleFromFileName(fileName)
                ?? "Untitled book"
        }
        if author.isEmpty, let found = BookSource.guessAuthor(fromText: parsed.text) {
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
            modelLabel: modelLabel(for: voice))
        projects.add(project)               // file-backed now (task 1) — no oversized UserDefaults write
        projectId = project.id
        stage = .chapters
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
