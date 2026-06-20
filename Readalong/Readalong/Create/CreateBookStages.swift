import SwiftUI

// MARK: - Source stage (upload .txt/.pdf over Wi-Fi)

/// First stage of book creation: upload the source text over the LAN server (`UploadServer` in
/// book-source mode), then show what was parsed — including the **text-coverage warning** for a
/// scanned/image-only PDF. The Continue/Cancel actions live together in the sheet's pinned bottom
/// action bar (see `CreateBookSheet.actionBar`), not inside this card, so they're always visible and
/// the navigation reads like a normal dialog; here the card just confirms what we extracted and lets
/// the user send a different file.
struct SourceStageView: View {
    @Environment(\.colorScheme) private var scheme
    let server: UploadServer
    let parsed: BookSource.Parsed?
    let parseError: String?
    /// True while a freshly-received upload is being read/parsed off the main thread (task 1).
    var isParsing: Bool = false
    /// True while the on-device LLM is repairing the extracted text (local backend only). A DISTINCT
    /// state from `isParsing` because cleaning a real book can take a while — the user must see it's
    /// working, with its own "Cleaning text with on-device AI…" card.
    var isCleaning: Bool = false
    /// A small, NON-blocking note shown once cleaning was skipped/failed (cleaner unreachable) — so the
    /// user knows generation will proceed on the raw extracted text. nil when cleaning ran (or wasn't
    /// attempted on the cloud backend).
    var cleanNote: String? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                SheetHeader(title: "Create a book",
                            subtitle: "Send the text you want narrated — a .txt or a PDF with real, selectable text.")

                uploadCard

                // Loading state while we read the upload — so it's obvious something's happening
                // (the user reported "I couldn't really tell that it was loading"). Cleaning is a SECOND,
                // longer phase after parsing on the local backend, with its own distinct card.
                if isCleaning {
                    cleaningCard
                } else if isParsing {
                    parsingCard
                } else if let parsed {
                    parsedCard(parsed)
                } else if let parseError {
                    WarningNote(verbatim: parseError)
                        .padding(.horizontal, 26).padding(.vertical, 18)
                        .background(scheme.controlFill, in: .rect(cornerRadius: 22))
                        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(scheme.hairline, lineWidth: 1))
                }

                // After a successful parse, if cleaning was skipped/failed, a calm non-blocking note so
                // the user knows we're proceeding on the raw text (never shown while still working).
                if let cleanNote, !isParsing, !isCleaning, parsed != nil {
                    Label(cleanNote, systemImage: "info.circle")
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // No-OCR caveat, always visible up front (the brief's text-coverage point).
                Label("Readalong narrates real text — it does not OCR images. A scanned PDF (pictures of pages) won't produce audio.",
                      systemImage: "info.circle")
                    .font(.system(size: 19)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 1100, alignment: .leading).frame(maxWidth: .infinity)
            .padding(.horizontal, Layout.edgeH).padding(.top, 44)
            .padding(.bottom, CreateBookSheet.scrollBottomPadding)
        }
    }

    /// Shown while the just-received file is being read/parsed (PDF text extraction can take a beat).
    private var parsingCard: some View {
        card(title: "Reading your book…", icon: "doc.text.magnifyingglass") {
            HStack(spacing: 18) {
                ProgressView().tint(Brand.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Reading your book…")
                        .font(.system(size: 22, weight: .semibold)).foregroundStyle(.primary)
                    Text("Extracting the text and checking it's narratable. This is quick for a .txt and a moment longer for a big PDF.")
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// Shown while the on-device LLM repairs the extracted text (local backend). A SEPARATE card from
    /// parsing because this step is slower — PDF extraction produces run-together words, broken
    /// hyphenation, and stray glyphs, and the cleaner fixes those (and strips frontmatter) before the
    /// book is split. The copy sets the expectation that a long book takes longer.
    private var cleaningCard: some View {
        card(title: "Cleaning text with on-device AI…", icon: "wand.and.sparkles") {
            HStack(spacing: 18) {
                ProgressView().tint(Brand.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Cleaning text with on-device AI…")
                        .font(.system(size: 22, weight: .semibold)).foregroundStyle(.primary)
                    Text("Repairing run-together words and broken hyphenation from the PDF, and trimming front-matter, so the narration and synced text read cleanly. A short story takes a few seconds; a long book can take a few minutes.")
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var uploadCard: some View {
        card(title: "Upload over Wi-Fi", icon: "wifi") {
            VStack(alignment: .leading, spacing: 14) {
                Text("On a phone or computer on the same Wi-Fi, open the address (or scan the code) and send your .txt or .pdf. It arrives here automatically.")
                    .font(.system(size: 19)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(alignment: .top, spacing: 40) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let url = server.urlString {
                            Text("OPEN ON YOUR DEVICE").font(.system(size: 16, weight: .bold)).tracking(1.5)
                                .foregroundStyle(.secondary)
                            Text(url)
                                .font(.system(size: 30, weight: .bold, design: .monospaced))
                                .foregroundStyle(Brand.accent)
                        }
                        Label(server.status,
                              systemImage: server.receivedSource != nil ? "checkmark.circle.fill" : "wifi")
                            .font(.system(size: 18))
                            .foregroundStyle(server.receivedSource != nil ? Brand.accent : .secondary)
                            .padding(.top, 4).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    if let url = server.urlString, let qr = QRImage.make(url) {
                        qr.resizable().frame(width: 200, height: 200)
                            .padding(14).background(.white).clipShape(.rect(cornerRadius: 20))
                            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(scheme.hairline, lineWidth: 1))
                    }
                }
            }
        }
    }

    /// Shows what we extracted + the coverage verdict. The Continue/Cancel actions live in the sheet's
    /// bottom action row (so they're together, like a normal dialog) — here we only confirm the
    /// extraction and, when coverage is poor, remind the user they can send a different file instead.
    private func parsedCard(_ parsed: BookSource.Parsed) -> some View {
        card(title: "Source received", icon: "doc.text.fill") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 24) {
                    metric("\(parsed.charCount.formattedGrouped)", "characters")
                    if let pages = parsed.pageCount { metric("\(pages)", "PDF page\(pages == 1 ? "" : "s")") }
                    let words = max(0, parsed.text.split(whereSeparator: { $0.isWhitespace }).count)
                    metric("\(words.formattedGrouped)", "words")
                }

                if let warning = parsed.coverage.warning {
                    WarningNote(verbatim: warning)
                } else {
                    Label("Looks good — there's plenty of selectable text to narrate.",
                          systemImage: "checkmark.seal.fill")
                        .font(.system(size: 20, weight: .medium)).foregroundStyle(Brand.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // First lines, so the user can sanity-check the extraction.
                Text(snippet(parsed.text))
                    .font(.system(size: 18, design: .serif)).foregroundStyle(.secondary)
                    .lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)

                // Continue + Cancel sit together at the bottom of the screen (the sheet footer). When
                // the extraction is poor, point the user back at the uploader above as the better move.
                Label(parsed.coverage == .ok
                      ? "Use the buttons at the bottom to continue, or send a different file above."
                      : "Send a different file above, or continue anyway with the buttons at the bottom.",
                      systemImage: "arrow.down.circle")
                    .font(.system(size: 18)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
        }
    }

    private func metric(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 30, weight: .bold)).foregroundStyle(.primary)
            Text(label).font(.system(size: 17)).foregroundStyle(.secondary)
        }
    }

    private func snippet(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return "“" + String(flat.prefix(220)).trimmingCharacters(in: .whitespaces) + "…”"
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

// MARK: - Chapters stage (per-chapter cost + generate)

/// The heart of Phase B: per chapter, show the character count + estimated cost (+20%), let the user
/// generate / re-generate / retry **one chapter at a time** with live progress and accumulating
/// cost, and a whole-book total. The generated book appears in the Library as chapters finish.
struct ChaptersStageView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(ApiKeyStore.self) private var apiKeys
    @Environment(VoiceStore.self) private var voices
    @Environment(LibraryStore.self) private var library
    @Environment(BookProjectStore.self) private var projects
    /// The app-level generation owner (task 5) — runs the work so leaving this sheet doesn't cancel
    /// it, and exposes the live state to re-bind to on return.
    @Environment(GenerationCoordinator.self) private var generation
    /// Which backend (this Mac vs cloud) generation runs against — local needs no API key.
    @Environment(TTSBackendStore.self) private var backend

    let projectId: String
    /// The narrator chosen at creation (fallback only); the live per-project narrator is the
    /// project's `currentVoiceId`, edited via the picker below (task 4).
    let selectedVoiceId: String?
    let onDownload: () -> Void

    private var project: BookProject? { projects.project(id: projectId) }
    /// The narrator that the NEXT generation will use (task 4): the project's current voice, or the
    /// creation-time fallback.
    private var currentVoice: Voice? {
        (project?.effectiveVoiceId ?? selectedVoiceId).flatMap { voices.voice(id: $0) }
    }
    /// Is THIS project's generation in flight (on the shared coordinator)?
    private var isGeneratingHere: Bool { generation.activeProjectId == projectId }
    /// The generator's live state, but only when it's generating for THIS project (so a stale
    /// generator from another project never shows here).
    private var liveGenerator: BookGenerator? { isGeneratingHere ? generation.generator : nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if let project {
                    header(project)

                    // Inline failure banner (task 4): if a generation for THIS project failed, surface
                    // it prominently with the message; retrying is the headline hold-to-confirm's job (the
                    // failed chapter is the next pending one), so generation never silently stops.
                    if let failure = generation.lastError, failure.projectId == projectId {
                        errorBanner(failure)
                    }

                    // Whole-book total + progress summary.
                    summaryCard(project)

                    // The primary action: generate the NEXT chapter (Chapter 1 on a fresh book), as a
                    // deliberate press-and-hold with its cost/time (tasks 1+3). Hidden once every
                    // chapter is done.
                    nextChapterCard(project)

                    // Narrator for the chapters not yet generated (task 4).
                    ChapterNarratorCard(projectId: projectId, currentVoiceId: project.effectiveVoiceId,
                                        enabled: !generation.isBusy)

                    // Per-chapter rows: status, live progress, and (for a finished chapter) Re-generate.
                    // Generating the NEXT pending chapter is the headline press-and-hold's job only.
                    VStack(spacing: 12) {
                        ForEach(Array(project.chapters.enumerated()), id: \.element.id) { _, ch in
                            ChapterRow(
                                chapter: ch,
                                voiceName: voiceName(forChapter: ch),
                                narratorModel: currentVoice?.model,
                                isActive: generation.isGenerating(projectId: projectId, chapterId: ch.id),
                                generator: liveGenerator,
                                canGenerate: (backend.isLocal || apiKeys.isConfigured) && !generation.isBusy,
                                onGenerate: { generate(chapterId: ch.id) },
                                onCancel: { generation.cancel() })
                        }
                    }
                    .focusSection()

                    // The key warning only applies to the cloud backend — local generation needs no key.
                    if backend.backend == .cloud && !apiKeys.isConfigured {
                        WarningNote("Add your DashScope API key in the Create tab before generating — generation is billed to your own key.")
                    }

                    // Download (enabled once at least one chapter is generated).
                    if project.anyGenerated {
                        Button {
                            onDownload()
                        } label: {
                            Label("Download the audiobook package", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.bordered).tint(Brand.accent)
                        .font(.system(size: 22, weight: .semibold))
                        .padding(.top, 6)
                    }
                } else {
                    Text("Book not found.").font(.system(size: 26)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 1100, alignment: .leading).frame(maxWidth: .infinity)
            .padding(.horizontal, Layout.edgeH).padding(.top, 44)
            .padding(.bottom, CreateBookSheet.scrollBottomPadding)
        }
    }

    /// The display name of the voice a chapter was generated with (task 4) — so an already-generated
    /// chapter shows the narrator it actually used, even after the user switched narrators.
    private func voiceName(forChapter ch: ProjectChapter) -> String? {
        guard ch.status == .done, let vid = ch.voiceId else { return nil }
        return voices.voice(id: vid)?.name
    }

    private func header(_ project: BookProject) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(project.title).font(.system(size: 44, weight: .bold)).foregroundStyle(.primary).lineLimit(2)
            Text("by \(project.author) · Narrator: \(currentVoice?.name ?? "Default")")
                .font(.system(size: 24)).foregroundStyle(.secondary)
        }
    }

    /// The inline error banner shown when a generation for this project failed (task 4). States what
    /// went wrong and points the user at the headline press-and-hold to retry (the single generate
    /// trigger — the failed chapter is the next pending one), plus a Dismiss, so the user is never left
    /// staring at a stalled screen with no feedback.
    private func errorBanner(_ failure: GenerationCoordinator.GenerationFailure) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Generation failed", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 24, weight: .bold)).foregroundStyle(Color(hex: 0xFFD479))
            Text(verbatim: failure.chapterTitle.isEmpty
                 ? failure.message
                 : "“\(failure.chapterTitle)” — \(failure.message)")
                .font(.system(size: 20, weight: .medium)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            // No Retry button here: a failed chapter is the next pending one, so retrying it is the
            // headline press-and-hold's job — keeping generation behind a SINGLE hold-to-confirm trigger
            // with no one-tap alternative. The banner just explains the failure and clears itself.
            Text("To try again, use “Generate the next chapter” above and press and hold.")
                .font(.system(size: 18)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Dismiss") { generation.clearError() }
                .buttonStyle(.bordered).tint(Brand.accent)
                .font(.system(size: 21, weight: .semibold))
        }
        .padding(.horizontal, 30).padding(.vertical, 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(scheme.panelFill, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(Color(hex: 0xFFD479).opacity(0.7), lineWidth: 1.5))
        .focusSection()
    }

    // MARK: - Next-chapter action (tasks 1 + 3)

    /// The headline "generate the next chapter" control: a press-and-hold button labeled with the
    /// next chapter's title and its exact cost + approximate time, plus the remaining-book picture so
    /// the user always knows what the next press costs. Becomes a "done" note when every chapter is
    /// generated. While THIS project is generating, it yields to the per-row live progress (the active
    /// row shows the bar) and shows a compact "generating…" line instead.
    @ViewBuilder
    private func nextChapterCard(_ project: BookProject) -> some View {
        if let next = project.nextChapterToGenerate {
            let isFirst = project.generatedCount == 0 && next.id == project.chapters.first?.id
            // The next generations use the project's current narrator; an instruct preset bills the
            // instruct upcharge, so quote the cost against that voice's model (task 3).
            let narratorModel = currentVoice?.model
            let cost = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: next.chars, model: narratorModel))
            let time = BookTimeEstimator.friendlyString(BookTimeEstimator.estimate(forChars: next.chars))
            let later = project.laterPendingChapters
            let laterChars = later.reduce(0) { $0 + $1.chars }

            VStack(alignment: .leading, spacing: 14) {
                Label(isFirst ? "Start with Chapter 1" : "Generate the next chapter",
                      systemImage: "wand.and.stars")
                    .font(.system(size: 26, weight: .semibold)).foregroundStyle(.primary)

                Text(nextChapterBlurb(isFirst: isFirst))
                    .font(.system(size: 19)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if isGeneratingHere {
                    // While generating here, the active row owns the live bar — keep this compact.
                    HStack(spacing: 14) {
                        ProgressView().tint(Brand.accent)
                        Text("Generating “\(next.title)”… you can leave this screen; we'll notify you when it's done.")
                            .font(.system(size: 19, weight: .medium)).foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HoldToConfirmButton(
                        title: "Press and hold to generate \(next.title)",
                        // Local generation is free on the user's Mac, so show "Free" instead of a price.
                        subtitle: backend.isLocal
                            ? "Free on your Mac · \(time)"
                            : "≈ \(CostEstimator.formatUSD(cost)) (incl. 20%) · \(time)",
                        systemImage: next.status == .failed ? "arrow.clockwise" : "waveform",
                        enabled: (backend.isLocal || apiKeys.isConfigured) && !generation.isBusy,
                        // A deliberately long hold (≈2.5s) so generation is never triggered by a stray
                        // press (it spends money on cloud, and is a real render either way). The single
                        // generate control on this screen.
                        holdDuration: 2.5) {
                            generate(chapterId: next.id)
                        }

                    if !later.isEmpty {
                        let laterCost = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: laterChars, model: narratorModel))
                        Text(backend.isLocal
                             ? "After this, \(later.count) more chapter\(later.count == 1 ? "" : "s") remain — generate them free on your Mac, one at a time."
                             : "After this, \(later.count) more chapter\(later.count == 1 ? "" : "s") remain — ≈ \(CostEstimator.formatUSD(laterCost)) (incl. 20%) to finish the book.")
                            .font(.system(size: 17)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, 30).padding(.vertical, 22)
            .background(scheme.panelFill, in: .rect(cornerRadius: 26))
            .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(Brand.accent.opacity(0.5), lineWidth: 1))
            .focusSection()
        } else {
            // Every chapter generated.
            Label("Every chapter is generated. “\(project.title)” is in your Library, ready to read.",
                  systemImage: "checkmark.seal.fill")
                .font(.system(size: 22, weight: .medium)).foregroundStyle(Brand.accent)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 30).padding(.vertical, 22)
                .background(scheme.panelFill, in: .rect(cornerRadius: 26))
                .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(Brand.accent.opacity(0.5), lineWidth: 1))
                .focusSection()
        }
    }

    private func summaryCard(_ project: BookProject) -> some View {
        // Quote both totals against the current narrator's model so an instruct preset's audiobook
        // narration reflects the instruct upcharge (task 3). The whole-book figure is an approximation
        // anyway (already-generated chapters may have used a different voice), but the live narrator is
        // the right basis for "what finishing this costs".
        let narratorModel = currentVoice?.model
        let total = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: project.totalChars, model: narratorModel))
        let remainingChapters = project.chapters.filter { $0.status != .done }
        let remainingChars = remainingChapters.reduce(0) { $0 + $1.chars }
        let remaining = CostEstimator.withMarkup(CostEstimator.estimateTTSCost(numChars: remainingChars, model: narratorModel))
        // Approximate time to generate everything still pending (task 5). Cheap char-based estimate
        // (this card re-renders during generation, so it avoids re-chunking every chapter each time).
        let remainingTime = BookTimeEstimator.friendlyString(
            BookTimeEstimator.estimate(forChars: remainingChars, chapterCount: remainingChapters.count))
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 28) {
                stat("\(project.generatedCount)/\(project.chapters.count)", "chapters done")
                stat("\(project.totalChars.formattedGrouped)", "total characters")
                // Local generation is free; show that instead of a cloud price.
                if backend.isLocal {
                    stat("Free", "on your Mac")
                } else {
                    stat("≈ \(CostEstimator.formatUSD(total))", "whole-book est.")
                }
                if !remainingChapters.isEmpty {
                    stat(remainingTime, "approx. time left")
                }
            }
            Text(summaryBlurb(project: project, remaining: remaining))
                .font(.system(size: 19)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 30).padding(.vertical, 22)
        .background(scheme.panelFill, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 28, weight: .bold)).foregroundStyle(.primary)
            Text(label).font(.system(size: 16)).foregroundStyle(.secondary)
        }
    }

    // MARK: generation

    /// Start a chapter on the app-level coordinator (task 5). It owns the Task + library reload +
    /// completion toast, so dismissing this sheet doesn't cancel the work. The narrator is resolved
    /// from the project's current voice inside `start`.
    /// The summary card's status line, worded for the active backend (free locally; billed on cloud).
    private func summaryBlurb(project: BookProject, remaining: Double) -> LocalizedStringKey {
        if project.allGenerated {
            return "All chapters generated. It's in your Library and ready to read."
        }
        if backend.isLocal {
            return "Generate chapters one at a time, free on your Mac. The book is already in your Library and usable with the chapters done so far."
        }
        return "Generate chapters one at a time — only what you generate is billed. Remaining: ≈ \(CostEstimator.formatUSD(remaining)) (incl. 20%). The book is already in your Library and usable with the chapters done so far."
    }

    /// The next-chapter explainer line, worded for the active backend — local generation is free on
    /// the user's Mac, so it drops the cloud's per-chapter billing language.
    private func nextChapterBlurb(isFirst: Bool) -> LocalizedStringKey {
        if backend.isLocal {
            return isFirst
                ? "Generate just the first chapter to start — it renders free on your Mac. You can add the rest one at a time afterward."
                : "Continue the book one chapter at a time. Each press generates the next chapter, free on your Mac."
        }
        return isFirst
            ? "Generate just the first chapter to start — you only pay for what you generate. You can add the rest one at a time afterward."
            : "Continue the book one chapter at a time. Each press generates the next chapter and bills only that chapter to your key."
    }

    private func generate(chapterId: String) {
        guard !generation.isBusy else { return }
        generation.start(projectId: projectId, chapterId: chapterId,
                         apiKeys: apiKeys, voices: voices, backend: backend,
                         projects: projects, library: library)
    }
}

// MARK: - Change-narrator-between-chapters card (task 4)

/// Lets the user pick the narrator for the chapters NOT yet generated, mid-project. Already-generated
/// chapters keep the voice they were made with (recorded per-chapter); this only affects the next
/// generations. Persists the choice into the `BookProject` (`currentVoiceId`) so it survives leaving
/// and resuming. Disabled while a generation is in flight (changing the voice mid-render would be
/// confusing — apply it to the next press instead).
private struct ChapterNarratorCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(VoiceStore.self) private var voices
    @Environment(BookProjectStore.self) private var projects
    let projectId: String
    let currentVoiceId: String?
    let enabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Narrator for the chapters ahead", systemImage: "person.wave.2.fill")
                .font(.system(size: 26, weight: .semibold)).foregroundStyle(.primary)

            Text("Change the voice (or a designed voice's style) for the chapters you haven't generated yet. Chapters already made keep their original narrator.")
                .font(.system(size: 19)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            FlowChips(items: voices.voices,
                      isSelected: { $0.id == currentVoiceId },
                      onTap: { v in if enabled { projects.setCurrentVoice(v.id, inProjectId: projectId) } },
                      label: { "\($0.name) · \($0.kind.label)" })
                .opacity(enabled ? 1 : 0.5)
                .allowsHitTesting(enabled)

            if !enabled {
                Text("Finish the current chapter to change the narrator for the next ones.")
                    .font(.system(size: 17)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 30).padding(.vertical, 22)
        .background(scheme.panelFill, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
    }
}

// MARK: - One chapter row

/// A chapter in the generation list: title, character count, estimated cost, and status. The row does
/// NOT offer a way to generate the NEXT pending chapter — that's the headline press-and-hold's sole
/// job (so there's exactly one generate trigger). A pending/failed row shows a passive status badge;
/// only an already-`.done` chapter gets an action (Re-generate), and the active chapter gets Cancel.
/// While generating, shows live progress + the accumulating estimated cost from the shared
/// `BookGenerator`.
private struct ChapterRow: View {
    @Environment(\.colorScheme) private var scheme
    let chapter: ProjectChapter
    /// Narrator name this chapter was generated with (task 4), shown once it's done.
    var voiceName: String? = nil
    /// The model the NEXT generation of this chapter would use (the project's current narrator), so the
    /// pre-generation cost estimate reflects an instruct preset's upcharge (task 3). nil → flash rate.
    var narratorModel: String? = nil
    let isActive: Bool
    let generator: BookGenerator?
    /// Whether the row's Re-generate action is available (an already-done chapter; false while the
    /// coordinator is busy). Pending/failed chapters have no row action — the headline drives those.
    let canGenerate: Bool
    /// Re-generate an already-`.done` chapter. NOT used for pending/failed (the headline handles the
    /// next pending chapter, including a failed one, as the single hold-to-confirm generate trigger).
    let onGenerate: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                statusIcon
                VStack(alignment: .leading, spacing: 4) {
                    Text(chapter.title).font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.primary).lineLimit(1)
                    HStack(spacing: 10) {
                        Text("\(chapter.chars.formattedGrouped) chars")
                            .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary)
                        Text("·").foregroundStyle(.secondary)
                        Text(CostEstimator.ttsEstimateString(numChars: chapter.chars, model: narratorModel))
                            .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                        if chapter.status == .done, chapter.duration > 0 {
                            // Once generated, show the real audio length + the narrator used.
                            Text("· \(formatTime(chapter.duration))")
                                .font(.system(size: 18)).foregroundStyle(.secondary)
                            if let voiceName {
                                Text("· \(voiceName)")
                                    .font(.system(size: 18)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        } else if !isActive {
                            // Not generated yet: an approximate time to generate it (task 5). Cheap
                            // char-based estimate to keep the row light.
                            Text("· \(BookTimeEstimator.friendlyString(BookTimeEstimator.estimate(forChars: chapter.chars))) to make")
                                .font(.system(size: 18)).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 16)
                actionButton
            }

            // Live progress for the active chapter.
            if isActive, let generator {
                liveProgress(generator)
            } else if chapter.status == .failed {
                Label("Last attempt failed — use “Generate the next chapter” above (press and hold) to try it again.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 16)).foregroundStyle(Color(hex: 0xFFD479))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 18)
        .background(scheme.controlFill, in: .rect(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22)
            .strokeBorder(chapter.status == .done ? Brand.accent.opacity(0.5) : scheme.hairline, lineWidth: 1))
    }

    @ViewBuilder
    private var actionButton: some View {
        if isActive {
            IconGlassButton(system: "stop.fill", label: "Cancel", enabled: true) { onCancel() }
        } else {
            switch chapter.status {
            case .pending:
                // No per-row Generate: the SINGLE generate trigger is the headline press-and-hold, which
                // always targets the next pending chapter. A row only shows a passive "queued" badge so it
                // never becomes a second one-tap path to generate the next chapter.
                statusBadge(system: "circle.dashed", label: "Queued")
            case .failed:
                // Likewise no per-row Retry: a failed chapter is the next pending one, so the headline's
                // hold-to-confirm (its icon flips to a retry glyph) re-runs it. The row just flags the
                // failure (the inline note below the row explains it).
                statusBadge(system: "exclamationmark.triangle.fill", label: "Failed")
            case .done:
                // Re-generate re-makes an ALREADY-finished chapter — a distinct action from "generate the
                // next chapter", so it stays on the row.
                IconGlassButton(system: "arrow.triangle.2.circlepath", label: "Re-generate", enabled: canGenerate) { onGenerate() }
            case .generating:
                statusBadge(system: "hourglass", label: "Working")
            }
        }
    }

    /// A passive, non-interactive status pill for a row whose generation isn't started here (pending /
    /// failed / transient generating). It must NOT be a button — the only control that starts the next
    /// chapter is the headline press-and-hold.
    private func statusBadge(system: String, label: LocalizedStringKey) -> some View {
        Label(label, systemImage: system)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(scheme.controlFill, in: .capsule)
            .overlay(Capsule().strokeBorder(scheme.hairline, lineWidth: 1))
    }

    private var statusIcon: some View {
        Image(systemName: iconName)
            .font(.system(size: 24, weight: .semibold))
            .foregroundStyle(chapter.status == .done ? Brand.accent : .secondary)
            .frame(width: 34)
    }
    private var iconName: String {
        if isActive { return "waveform.badge.mic" }
        switch chapter.status {
        case .done:    return "checkmark.circle.fill"
        case .failed:  return "exclamationmark.circle"
        default:       return "circle"
        }
    }

    /// The live progress for the active chapter (task 2): a progress bar plus "chunk N of M",
    /// "characters generated so far / total", and the accumulating estimated cost — all read straight
    /// off the shared `BookGenerator`'s lightweight counters (no extra work/polling).
    private func liveProgress(_ generator: BookGenerator) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: max(0, min(1, generator.progress)))
                .tint(Brand.accent)

            // Phase + the accumulating cost.
            HStack(spacing: 14) {
                Text(verbatim: phaseText(generator.phase))   // already localized (and may carry chunk #s)
                    .font(.system(size: 17, weight: .medium)).foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text("Spent so far: ≈ \(CostEstimator.formatUSD(generator.spentUSD))")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(Brand.accent)
            }

            // Chunk N of M + characters generated so far / total.
            HStack(spacing: 14) {
                if generator.chunkCount > 0 {
                    Label("Chunk \(generator.chunkIndex) of \(generator.chunkCount)", systemImage: "square.stack.3d.up")
                        .font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
                }
                if generator.charsTotal > 0 {
                    Label("\(generator.charsDone.formattedGrouped) / \(generator.charsTotal.formattedGrouped) chars",
                          systemImage: "textformat.123")
                        .font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func phaseText(_ phase: BookGenerator.Phase) -> String {
        switch phase {
        case .idle:                       return String(localized: "Preparing…")
        case .chunking:                   return String(localized: "Splitting into chunks…")
        case .synthesizing(let c, let n): return String(localized: "Synthesizing chunk \(c) of \(n)…")
        case .assembling:                 return String(localized: "Stitching audio + timing…")
        case .writing:                    return String(localized: "Saving to your Library…")
        case .done:                       return String(localized: "Done.")
        case .cancelled:                  return String(localized: "Cancelled.")
        case .failed(let m):              return m   // a provider/error message, shown verbatim
        }
    }
}

// MARK: - Download the finished audiobook

/// Hand off the generated package (per-chapter WAVs + readalong.json) over the LAN server in
/// download mode — URL + QR — so the user can keep/share it or move it to another device. Mirrors
/// `DownloadVoiceSheet`, but with the book's package files and book-flavored copy.
struct BookDownloadView: View {
    @Environment(\.colorScheme) private var scheme
    let project: BookProject

    @State private var server = UploadServer()
    @State private var fileCount = 0
    @State private var totalBytes = 0
    /// The cleaned full-text export filename (`<Slug>_clean.txt`) when the package contains one, so the
    /// download view can call it out explicitly. nil when the book wasn't cleaned (cloud / cleaner
    /// unreachable) and no such file exists.
    @State private var cleanTextName: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                SheetHeader(title: "Download “\(project.title)”",
                            subtitle: "Grab the whole audiobook — the audio and the readalong.json — to keep, share, or move to another device.")

                HStack(alignment: .top, spacing: 56) {
                    VStack(alignment: .leading, spacing: 18) {
                        step("1", "On a phone or computer on the same Wi-Fi, open the address (or scan the code).")
                        step("2", "Download the files: \(fileCount) item\(fileCount == 1 ? "" : "s") (\(byteString)).")
                        step("3", "Keep them, or drop them into Readalong's “Add a Book” uploader on another device.")

                        if let url = server.urlString {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("OPEN ON YOUR DEVICE").font(.system(size: 18, weight: .bold)).tracking(1.5)
                                    .foregroundStyle(.secondary)
                                Text(url)
                                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Brand.accent)
                            }
                            .padding(.top, 8)
                        }

                        Label("\(project.generatedCount) of \(project.chapters.count) chapters included. Generate the rest first to include them.",
                              systemImage: project.allGenerated ? "checkmark.circle.fill" : "info.circle")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(project.allGenerated ? Brand.accent : .secondary)
                            .padding(.top, 6).fixedSize(horizontal: false, vertical: true)

                        // Call out the cleaned full-text file when the package has one, so the user
                        // knows the repaired narrative is downloadable too (not just the audio + sync).
                        if let cleanTextName {
                            Label("Includes the cleaned full text “\(cleanTextName)” — the de-garbled, front-matter-trimmed narrative as plain text.",
                                  systemImage: "doc.plaintext")
                                .font(.system(size: 18)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Label(server.status, systemImage: "wifi")
                            .font(.system(size: 18)).foregroundStyle(.secondary)
                            .padding(.top, 2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    if let url = server.urlString, let qr = QRImage.make(url) {
                        qr.resizable().frame(width: 300, height: 300)
                            .padding(20).background(.white).clipShape(.rect(cornerRadius: 26))
                            .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
                    }
                }
            }
            .frame(maxWidth: 1100, alignment: .leading).frame(maxWidth: .infinity)
            .padding(.horizontal, Layout.edgeH).padding(.top, 44)
            .padding(.bottom, CreateBookSheet.scrollBottomPadding)
        }
        .onAppear { startExport() }
        .onDisappear { server.stop() }
    }

    private func step(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Text(n).font(.system(size: 22, weight: .bold)).foregroundStyle(Brand.onAccent)
                .frame(width: 38, height: 38).background(Brand.accent, in: .circle)
            Text(text).font(.system(size: 22)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 600, alignment: .leading)
        }
    }

    private var byteString: String {
        totalBytes < 1_048_576
            ? String(format: "%.0f KB", Double(totalBytes) / 1024)
            : String(format: "%.1f MB", Double(totalBytes) / 1_048_576)
    }

    /// Load the package folder's files into memory and start the LAN server in book-download mode.
    private func startExport() {
        let folder = BookPackageWriter.folderURL(projectId: project.id, title: project.title)
        var files: [String: Data] = [:]
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            for url in entries where !url.hasDirectoryPath {
                if let data = try? Data(contentsOf: url) { files[url.lastPathComponent] = data }
            }
        }
        fileCount = files.count
        totalBytes = files.values.reduce(0) { $0 + $1.count }
        // Note the cleaned full-text export (if present) so the view can call it out by name. It's
        // already among `files` (every folder file is served); this just surfaces it explicitly.
        let expectedClean = BookPackageWriter.cleanTextFileName(bookTitle: project.title)
        cleanTextName = files[expectedClean] != nil ? expectedClean : nil
        server.startDownloadMode(title: project.title, files: files, kind: .book)
    }
}
