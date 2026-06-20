import SwiftUI

// MARK: - Create tab root

/// The "Create" tab. Owns the credential store, the voice store, a `BookProjectStore`, and a
/// `DashScopeClient`, and switches between a clean first-run API-key onboarding card and the studio
/// (Voice Lab + Create-a-book) once a key is configured. Matches the app's glass aesthetic
/// (BackgroundBlooms, panel fills, accent focus) and tvOS focus model.
///
/// Setup is one-time: the key lives in the Keychain (`ApiKeyStore`), so it persists across launches.
/// `isConfigured` gates the two states; the `ApiKeyStore.apiKey` setter posts an observation mutation
/// so flipping configured→… happens immediately after a save (no relaunch), and the setup card is
/// then replaced by the studio — never re-prompted. Changing/removing the key later is an
/// unobtrusive entry at the bottom of the studio, not a blocking card.
struct CreateView: View {
    @Environment(\.colorScheme) private var scheme
    // These stores back the whole tab; @State so they live for the tab's lifetime. They're also
    // injected into the environment so sheets can read them without prop-drilling.
    @State private var apiKeys = ApiKeyStore()
    @State private var voices = VoiceStore()
    @State private var bookProjects = BookProjectStore()
    /// Which TTS backend the tab generates against. Defaults to **local** (this user's Mac) — see
    /// `TTSBackendStore` — so the studio is reachable and books generate for free without a cloud key.
    @State private var backend = TTSBackendStore()

    var body: some View {
        ZStack {
            BackgroundBlooms()
            // The studio is always the entry point now: the local backend (the default) generates for
            // free with no key, so there's nothing to set up first. The cloud key is entered on demand
            // from the studio's "API key" row / backend card (the `ApiKeySetupView` settings sheet),
            // never as a blocking full-screen gate — so switching to Cloud without a key can't trap the
            // user away from the studio (and from switching back to local).
            StudioView()
        }
        .environment(apiKeys)
        .environment(voices)
        .environment(bookProjects)
        .environment(backend)
    }
}

// MARK: - Studio (configured-state Create tab)

/// The configured Create tab: a header and three clear sections — **Voices** (an *audition* list:
/// tap a voice to hear it), **Create a book**, and a small **API key** management entry at the
/// bottom. The whole tab is one `ScrollView`; each section is its own `.focusSection()` and every
/// row is independently focusable, so the remote moves DOWN/UP through the content and the focus
/// engine auto-scrolls to keep the focused element on screen (the proven tvOS reading pattern,
/// mirroring the Legal screen).
private struct StudioView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(ApiKeyStore.self) private var apiKeys
    @Environment(VoiceStore.self) private var voices
    @Environment(BookProjectStore.self) private var bookProjects
    @Environment(TTSBackendStore.self) private var backend

    @State private var sheet: LabSheet?

    /// Which modal flow is open. One enum keeps `.sheet(item:)` simple and focus tidy.
    private enum LabSheet: Identifiable {
        case design, clone, settings
        case rename(Voice), download(Voice)
        case newBook                 // start the Create-a-Book flow
        case resumeBook(String)      // resume an in-progress project by id
        var id: String {
            switch self {
            case .design: return "design"
            case .clone: return "clone"
            case .settings: return "settings"
            case .rename(let v): return "rename-\(v.id)"
            case .download(let v): return "download-\(v.id)"
            case .newBook: return "newBook"
            case .resumeBook(let id): return "resumeBook-\(id)"
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header

                // Primary action: clone your own voice (spends on enroll, so the flow shows its own
                // tiny cost estimate inside its sheet).
                //
                // The "Design a voice" entry point was intentionally REMOVED here: that flow couldn't
                // actually design a bespoke voice (it only pinned a base preset + a style directive), so
                // it's no longer reachable from the UI. The code is deliberately RETAINED for a possible
                // future re-implementation — `DesignVoiceSheet` still exists, and the `LabSheet.design`
                // case + its `.sheet` handler (and the DEBUG `present=design` launch-arg seam) are left
                // in place, harmlessly unreachable. To bring the feature back, re-add an
                // `IconGlassButton(... "Design a voice") { sheet = .design }` button here.
                HStack(spacing: 18) {
                    IconGlassButton(system: "waveform.badge.mic", label: "Clone your voice") { sheet = .clone }
                    Spacer(minLength: 0)
                }
                .focusSection()

                // Voices — an audition list. Tap a voice to HEAR it; narrator selection for a book
                // is a separate, explicit step inside the Create-a-book flow.
                VoicesListSection(
                    onRename: { sheet = .rename($0) },
                    onDownload: { sheet = .download($0) }
                )

                // Create a Book — the book-generation flow, alongside the Voice Lab.
                CreateBookSection(
                    onNew: { sheet = .newBook },
                    onResume: { sheet = .resumeBook($0) }
                )

                // Generation backend — this Mac (free, local, the default) vs the cloud (billed).
                BackendSection()

                // Unobtrusive key management (the setup is one-time; this is the tucked-away way to
                // change or remove it later — never a blocking card).
                ApiKeyManageRow { sheet = .settings }

                Label(footerNote, systemImage: "lock.fill")
                    .font(.system(size: 22)).foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
            .frame(maxWidth: 1320, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Layout.edgeH).padding(.top, 44).padding(.bottom, 90)
        }
        .sheet(item: $sheet) { which in
            switch which {
            case .design:           DesignVoiceSheet()
            case .clone:            CloneVoiceSheet()
            case .settings:         ApiKeySetupView(firstRun: false)
            case .rename(let v):    RenameVoiceSheet(voice: v)
            case .download(let v):  DownloadVoiceSheet(voice: v)
            case .newBook:          CreateBookSheet()
            case .resumeBook(let id): CreateBookSheet(existingProjectId: id)
            }
        }
        #if DEBUG
        // Screenshot/UI-test seam (mirrors `launchArg("present")` in LibraryView): open a given Create
        // sheet straight away so an automated run can capture it without remote navigation. DEBUG-only.
        .onAppear {
            switch launchArg("present") {
            case "design":   sheet = .design
            case "clone":    sheet = .clone
            case "newbook":  sheet = .newBook
            case "settings": sheet = .settings
            case "download": if let v = voices.voices.first { sheet = .download(v) }
            default:         break
            }
        }
        #endif
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Create").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
            Text("Your studio — audition voices and generate read-along books")
                .font(.system(size: 26)).foregroundStyle(.secondary)
        }
        .padding(.bottom, 4)
    }

    /// The footer privacy/billing line — reflects the active backend so it's never misleading: local
    /// generation is free + private on the user's Mac; cloud generation is billed to their key.
    private var footerNote: LocalizedStringKey {
        backend.isLocal
            ? "Voices and books are created on this Apple TV, generated on your Mac over Wi-Fi — free, private, and offline. No cloud, no quotas."
            : "Voices and books are created on this Apple TV. Generation uses your own DashScope key — you're billed per character."
    }
}

// MARK: - Voices list (an audition list)

/// The Voices section. Reads as an **audition list**: each row's main action plays a short sample
/// of that voice (saved clip if present, otherwise a quick fixed-phrase synth). Choosing which
/// voice *narrates a book* is a separate, explicit step in the Create-a-book flow's narrator picker
/// — so it's deliberately NOT the row tap here. (Setting a standalone default narrator is still
/// available as a per-row context-menu action for anyone who wants it.)
private struct VoicesListSection: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(ApiKeyStore.self) private var apiKeys
    @Environment(VoiceStore.self) private var voices
    let onRename: (Voice) -> Void
    let onDownload: (Voice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 24) {
                Label("Voices", systemImage: "person.2.wave.2.fill")
                    .font(.system(size: 30, weight: .semibold)).foregroundStyle(.primary)
                Spacer(minLength: 24)
                Text("\(voices.voices.count) voice\(voices.voices.count == 1 ? "" : "s")")
                    .font(.system(size: 22, weight: .medium)).foregroundStyle(.secondary)
            }

            Text("Tap a voice to hear a short sample. Pick the narrator for a book inside “Create a book.”")
                .font(.system(size: 20)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 12) {
                ForEach(voices.voices) { voice in
                    VoiceRow(voice: voice,
                             onRename: { onRename(voice) },
                             onDelete: { voices.delete(id: voice.id) },
                             onDownload: { onDownload(voice) })
                }
            }
        }
        .padding(.horizontal, 34).padding(.vertical, 26)
        .background(scheme.panelFill, in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(scheme.hairline, lineWidth: 1))
        // One focus region so DOWN steps cleanly through rows (matches Storage/Legal sections).
        .focusSection()
    }
}

/// One voice as a **whole-row audition button**: the entire row is focusable and tapping it plays a
/// sample (the saved WAV if present, otherwise a short fixed-phrase synth that's then cached so
/// replays are instant + free). A trailing play/stop/loading glyph + tiny cost hint communicate
/// state. Default-narrator selection is intentionally NOT the tap — it lives in the context menu —
/// so the list reads purely as "hear how each voice sounds".
private struct VoiceRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(ApiKeyStore.self) private var apiKeys
    @Environment(VoiceStore.self) private var voices
    @Environment(TTSBackendStore.self) private var backend
    let voice: Voice
    let onRename: () -> Void
    let onDelete: () -> Void
    let onDownload: () -> Void

    @State private var player = VoiceSamplePlayer()
    @State private var busy = false
    @State private var error: String?
    /// This session's last LOCAL render of this voice, so replays are instant without clobbering the
    /// persisted (cloud) sample. Not persisted — it's a free, fast local preview, re-made on demand.
    @State private var localSampleCache: Data?

    /// The fixed phrase used for a quick "play sample" preview synth.
    private static let samplePhrase = "Hello, this is how I sound when I read to you."

    /// Whether tapping would actually spend (hit DashScope). We synth ONLY when there's neither a
    /// saved sample WAV nor a bundled preset sample to play. Presets always ship a bundled sample,
    /// so they're never in this case — they audition for free. Drives the cost hint + the affordance.
    private var wouldSynthesize: Bool { voice.sampleURL == nil && voice.bundledSampleURL == nil }

    /// The secondary descriptor line under the voice name:
    ///   * **preset**   → just the GENDER — "Female" or "Male". Per product direction presets no longer
    ///     show a tone/accent description (the seeds set `tone` to ""), so this is gender-only. If the
    ///     gender is somehow missing on an old record, fall back to the kind label ("Preset") so the row
    ///     is never blank — note the small "Preset" chip beside the name still marks it as a preset.
    ///   * **designed** → the short style summary (`tone`) if any, else the saved directive, else "Designed".
    ///   * **cloned**   → "Cloned".
    private var subtitle: String {
        switch voice.kind {
        case .preset:
            // Gender-only. Trim so a stray whitespace-only value falls back rather than rendering blank.
            let gender = voice.gender?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let gender, !gender.isEmpty { return gender }
            return voice.kind.label
        case .designed:
            // Prefer the short tone summary (e.g. "Deep, authoritative documentary"); fall back to
            // the directive (older designed voices stored only the prompt) so the row's never blank.
            let summary = (voice.tone?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? voice.designPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let summary, !summary.isEmpty {
                return "\(voice.kind.label) · \(summary)"
            }
            return voice.kind.label
        case .cloned:
            return voice.kind.label
        }
    }

    var body: some View {
        // The whole row is the audition control: a borderless Button styled by `RowStyle`, which
        // reads `isFocused` to draw the accent border/scale. Tap = play/stop the sample.
        Button { playSample() } label: { rowContent }
            .buttonStyle(RowStyle())
            .overlay(alignment: .bottomLeading) {
                if let error {
                    Text(error).font(.system(size: 15)).foregroundStyle(.secondary)
                        .padding(.leading, 22).padding(.bottom, 4).lineLimit(1)
                }
            }
            // tvOS context menu (menu button on the focused row): the *explicit* secondary actions —
            // set this voice as the default narrator, rename, download, delete. Never the main tap.
            .contextMenu {
                Button {
                    apiKeys.defaultVoiceId = voice.providerVoiceId
                } label: { Label("Set as default narrator", systemImage: "person.wave.2.fill") }
                Button { onRename() } label: { Label("Rename", systemImage: "pencil") }
                Button { onDownload() } label: { Label("Download", systemImage: "square.and.arrow.up") }
                Button(role: .destructive) { onDelete() } label: { Label("Delete", systemImage: "trash") }
            }
            .accessibilityLabel(Text(verbatim: voice.name))
            .accessibilityHint(Text("Plays a sample of this voice"))
    }

    private var rowContent: some View {
        HStack(spacing: 18) {
            Image(systemName: busy ? "hourglass" : (player.isPlaying ? "stop.fill" : voice.kind.symbol))
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Brand.accent)
                .frame(width: 40)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(voice.name).font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.primary).lineLimit(1)
                    // A small kind chip for presets so the gender line below isn't mistaken for a
                    // user's own voice; designed/cloned carry their kind in the subtitle instead.
                    if voice.kind == .preset {
                        Text(voice.kind.label)
                            .font(.system(size: 14, weight: .semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.vertical, 3)
                            .background(scheme.controlFill, in: .capsule)
                    }
                }
                // The descriptor line. For a preset this is just the gender ("Female" / "Male");
                // designed/cloned show their kind (+ design prompt). Same secondary color / size as
                // before so it matches the row's typography.
                HStack(spacing: 10) {
                    Text(subtitle).font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.secondary).lineLimit(1)
                    if apiKeys.defaultVoiceId == voice.providerVoiceId {
                        Text("· default narrator").font(.system(size: 18)).foregroundStyle(Brand.accent)
                            .lineLimit(1)
                    } else if voice.kind != .preset, voice.sampleFile != nil {
                        Text("· sample saved").font(.system(size: 18)).foregroundStyle(.secondary)
                    }
                }
            }

            Spacer(minLength: 16)

            // Cost hint ONLY on the CLOUD backend when a tap would actually synth (non-preset, no saved
            // sample and no bundled clip). Presets/clips audition free; the local backend is always free,
            // so no price is shown there.
            if wouldSynthesize && backend.backend == .cloud {
                Text(CostEstimator.ttsEstimateString(numChars: Self.samplePhrase.count))
                    .font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            // A non-interactive glyph echoing the state — the whole row IS the play button, so this
            // is just the affordance (the row's accent border, via RowStyle, shows focus).
            Image(systemName: busy ? "hourglass" : (player.isPlaying ? "stop.fill" : "play.fill"))
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Brand.accent)
                .frame(width: 40)
        }
    }

    /// Play, in order of preference:
    ///   1. a saved sample WAV (any voice that's been auditioned/synthesized before), then
    ///   2. the BUNDLED preset sample (presets ship one → instant, offline, free — no client call), then
    ///   3. (non-preset voices only, no saved sample) synth the fixed phrase and cache it so the next
    ///      replay is instant + free. Requires the API key for that synth path.
    /// Presets always have a bundled sample, so they NEVER reach the synth branch — auditioning a
    /// preset costs nothing and works with or without a key configured.
    private func playSample() {
        if player.isPlaying { player.stop(); return }
        if busy { return }
        error = nil

        if backend.isLocal {
            // LOCAL backend: audition through the Mac so the preview matches what a book will actually
            // sound like (the matched Qwen voice), NOT the bundled cloud sample. Replay this session's
            // cached local render instantly; otherwise synth it (free, a couple seconds on the Mac).
            if let data = localSampleCache {
                if !player.play(data) { error = "Couldn't play the audio." }
                return
            }
            synthAndPlay()
            return
        }

        // CLOUD backend (unchanged): saved sample → bundled preset sample → synth+cache (needs a key).
        if let url = voice.sampleURL {
            if !player.play(url: url) { error = "Couldn't play the saved sample." }
            return
        }
        if let url = voice.bundledSampleURL {
            if !player.play(url: url) { error = "Couldn't play the sample." }
            return
        }
        guard apiKeys.isConfigured else { error = "Add your DashScope API key first."; return }
        synthAndPlay()
    }

    /// Synthesize the fixed sample phrase via the ACTIVE backend's engine, play it, and cache it:
    /// locally in this session (free, not persisted) or — on cloud — persisted so replays are free.
    /// A designed voice carries a style `instructions` so its sample is synthesized WITH the style;
    /// presets/cloned voices pass nil instructions and synth plainly. The local engine maps the voice
    /// onto its own models (CustomVoice/VoiceDesign).
    private func synthAndPlay() {
        busy = true
        let isLocal = backend.isLocal
        Task {
            do {
                let engine = backend.makeEngine(apiKeys: apiKeys)
                let wav = try await engine.synthesize(text: Self.samplePhrase,
                                                      voice: voice.providerVoiceId,
                                                      model: voice.model,
                                                      instructions: voice.instructions)
                busy = false
                if isLocal {
                    localSampleCache = wav               // session-only; don't clobber the cloud sample
                } else {
                    voices.saveSample(wav, for: voice.id)   // persist so cloud replays are free
                }
                if !player.play(wav) { error = "Couldn't play the audio." }
            } catch {
                busy = false
                self.error = (error as? LocalTTSClient.LocalTTSError)?.errorDescription
                    ?? (error as? DashScopeClient.DashScopeError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }
}

/// Button style for a focusable list row: a glass control fill that gains the app's accent
/// border + lift when focused (so the audition rows read like the rest of the app's focusable
/// cards). Used by `VoiceRow` and `BookProjectRow`.
private struct RowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Content(pressed: configuration.isPressed) { configuration.label }
    }
    private struct Content<Label: View>: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let pressed: Bool
        @ViewBuilder let label: () -> Label
        var body: some View {
            label()
                .padding(.horizontal, 22).padding(.vertical, 16)
                .background(scheme.controlFill, in: .rect(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20)
                    .strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
                .scaleEffect(pressed ? 1.01 : (focused ? 1.025 : 1))
                .shadow(color: .black.opacity(focused ? 0.3 : 0), radius: focused ? 16 : 0, y: 5)
                .animation(Layout.focusSpring, value: focused)
                .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}

// MARK: - Create a Book section

/// The Create-tab entry point for book generation: a "Create a book" button plus a list of
/// in-progress projects to resume (each resumable, generated chapter-by-chapter). Lives alongside
/// the Voice Lab in the Create tab, styled to match.
private struct CreateBookSection: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(BookProjectStore.self) private var bookProjects
    let onNew: () -> Void
    let onResume: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 24) {
                Label("Create a book", systemImage: "books.vertical.fill")
                    .font(.system(size: 30, weight: .semibold)).foregroundStyle(.primary)
                Spacer(minLength: 24)
                IconGlassButton(system: "plus", label: "New book") { onNew() }
            }

            Text("Turn a .txt or PDF into a narrated read-along book in your own voice or a preset — generated chapter-by-chapter, billed to your DashScope key. Finished books appear in your Library.")
                .font(.system(size: 20)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if bookProjects.projects.isEmpty {
                Label("No books in progress yet. “New book” to start.", systemImage: "sparkles")
                    .font(.system(size: 20)).foregroundStyle(.secondary).padding(.top, 4)
            } else {
                VStack(spacing: 12) {
                    ForEach(bookProjects.projects) { project in
                        BookProjectRow(project: project,
                                       onResume: { onResume(project.id) },
                                       onDelete: { bookProjects.delete(id: project.id) })
                    }
                }
            }
        }
        .padding(.horizontal, 34).padding(.vertical, 26)
        .background(scheme.panelFill, in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
    }
}

/// One in-progress book project as a focusable row: title, progress (chapters done), Resume / Open.
/// Tapping the row resumes/opens it; Delete is in the context menu.
private struct BookProjectRow: View {
    @Environment(\.colorScheme) private var scheme
    let project: BookProject
    let onResume: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button { onResume() } label: {
            HStack(spacing: 18) {
                Image(systemName: project.allGenerated ? "checkmark.circle.fill" : "book.closed.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(project.allGenerated ? Brand.accent : .secondary)
                    .frame(width: 40)

                VStack(alignment: .leading, spacing: 4) {
                    Text(project.title).font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.primary).lineLimit(1)
                    Text("\(project.generatedCount)/\(project.chapters.count) chapters · by \(project.author)")
                        .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                }

                Spacer(minLength: 16)
                Image(systemName: "arrow.right")
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 40)
            }
        }
        .buttonStyle(RowStyle())
        .contextMenu {
            Button { onResume() } label: { Label(project.allGenerated ? "Open" : "Resume", systemImage: "arrow.right") }
            Button(role: .destructive) { onDelete() } label: { Label("Delete project", systemImage: "trash") }
        }
        .accessibilityLabel(Text(verbatim: project.title))
    }
}

// MARK: - API key management entry (studio)

/// The tucked-away "change / remove your key" entry shown at the bottom of the studio. The setup is
/// one-time and persistent (Keychain), so this is deliberately small and unobtrusive — opening it
/// shows the same setup view as a dismissable sheet.
private struct ApiKeyManageRow: View {
    @Environment(\.colorScheme) private var scheme
    let onOpen: () -> Void

    var body: some View {
        Button { onOpen() } label: {
            HStack(spacing: 18) {
                Image(systemName: "key.fill")
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(Brand.accent)
                    .frame(width: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text("API key").font(.system(size: 24, weight: .semibold)).foregroundStyle(.primary)
                    Text("Connected · change or remove your DashScope key")
                        .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 16)
                Image(systemName: "chevron.right")
                    .font(.system(size: 22, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 40)
            }
        }
        .buttonStyle(RowStyle())
        .focusSection()
        .accessibilityLabel(Text("API key settings"))
    }
}

// MARK: - Generation backend (local Mac vs cloud)

/// The Create-tab card for choosing WHERE generation runs: **This Mac (local)** — free, private,
/// offline, the default — or **Cloud (DashScope)** — billed to the user's key. For local it shows the
/// Mac's server address (editable) and a free "Test connection" that hits `/health`; for cloud it
/// points at the API-key row below. Styled to match the other studio sections.
private struct BackendSection: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(ApiKeyStore.self) private var apiKeys
    @Environment(TTSBackendStore.self) private var backend

    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false

    var body: some View {
        @Bindable var backend = backend
        VStack(alignment: .leading, spacing: 18) {
            Label("Generation backend", systemImage: "cpu")
                .font(.system(size: 30, weight: .semibold)).foregroundStyle(.primary)

            Text("Where audiobooks are generated. This Mac is free, private, and offline — keep the TTS server running while you generate. Cloud uses your DashScope key and is billed per character.")
                .font(.system(size: 20)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Local / Cloud selector — two glass chips, the active one checked.
            HStack(spacing: 14) {
                SelectableChip(text: TTSBackend.local.label, selected: backend.backend == .local) {
                    backend.backend = .local; testResult = nil
                }
                SelectableChip(text: TTSBackend.cloud.label, selected: backend.backend == .cloud) {
                    backend.backend = .cloud; testResult = nil
                }
            }

            if backend.backend == .local {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Mac server address")
                        .font(.system(size: 22, weight: .semibold)).foregroundStyle(.primary)
                    SecureishField(placeholder: "http://192.168.4.216:8123",
                                   text: $backend.localBaseURL, secure: false)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button { testLocal() } label: {
                        Label(testing ? "Testing…" : "Test connection",
                              systemImage: testing ? "hourglass" : "antenna.radiowaves.left.and.right")
                            .foregroundStyle(Brand.onAccent)
                    }
                    .buttonStyle(.bordered).tint(Brand.accent)
                    .font(.system(size: 22, weight: .semibold))
                    .disabled(testing)

                    if let testResult {
                        Label(testResult, systemImage: testOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(testOK ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(Color(hex: 0xFFD479)))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text("On your Mac: uv run python scripts/tts_server.py --host 0.0.0.0 --port 8123")
                        .font(.system(size: 17, design: .monospaced)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(apiKeys.isConfigured
                     ? "Using your DashScope key (managed below)."
                     : "Add your DashScope key below to generate on the cloud.")
                    .font(.system(size: 20)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 34).padding(.vertical, 26)
        .background(scheme.panelFill, in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
    }

    /// Probe the Mac's `/health` — proves the server is reachable on the LAN. Free; no render.
    private func testLocal() {
        testing = true
        testResult = nil
        Task {
            do {
                let health = try await backend.makeLocalClient().health()
                testOK = health.ok
                let models = health.loaded.isEmpty
                    ? "no models loaded yet — they load on first use"
                    : "\(health.loaded.count) model(s) resident"
                testResult = health.ok
                    ? "Connected to your Mac — \(models)."
                    : "Server reachable but reported not ready."
            } catch {
                testOK = false
                testResult = (error as? LocalTTSClient.LocalTTSError)?.errorDescription
                    ?? error.localizedDescription
            }
            testing = false
        }
    }
}

// MARK: - API key setup / settings

/// First-run onboarding card (and the later "API key" settings sheet). Enters the DashScope key
/// (stored in the Keychain), with a "Test connection" that does a tiny real synth. The user only
/// ever deals with their key — the endpoint is a fixed internal default (`ApiKeyStore.defaultBaseURL`),
/// deliberately NOT shown, so there's nothing to misconfigure.
///
/// The key field is a standard `SecureField` (via `SecureishField`) that takes focus on appear, so
/// tvOS raises its on-screen keyboard — and, when a nearby iPhone is signed in to the same iCloud
/// account, the system's "type on a nearby iPhone" (Continuity keyboard) prompt. That prompt is
/// system-provided; there's no API to force it, only to make a real text field the focused first
/// responder, which we do here. See `// VERIFY ON DEVICE` below.
///
/// One-time by design: on save, the `ApiKeyStore.apiKey` setter mutates an observed key path, so
/// the root `CreateView` immediately re-evaluates `isConfigured` and replaces this card with the
/// studio — no relaunch, no re-prompt. The default-narrator chooser deliberately is NOT here
/// anymore (it cluttered onboarding and duplicated the book flow's narrator picker); the narrator
/// is chosen explicitly per book, and a per-voice "Set as default narrator" lives in the studio's
/// voice context menu.
private struct ApiKeySetupView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(ApiKeyStore.self) private var apiKeys
    /// First-run shows it full-bleed in the tab; the settings entry shows it as a dismissable sheet.
    let firstRun: Bool

    @State private var keyField = ""
    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false
    /// Presents the Wi-Fi "upload your API-key CSV" sheet (the keyboard-free alternative to typing the
    /// key). On success it stores the key via `ApiKeyStore.applyFromCSV`, so `isConfigured` flips.
    @State private var showUpload = false
    /// Drives focus straight onto the key TextField on appear. That's what makes tvOS bring up its
    /// keyboard (and offer the nearby-iPhone Continuity option) the moment the setup is shown.
    @FocusState private var focusKey: Bool

    private var keyEmpty: Bool { keyField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(firstRun ? "Set up Create" : "DashScope API key")
                        .font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
                    Text(firstRun
                         ? "One-time setup. Bring your own DashScope (Alibaba Cloud) key — generation is billed to your account, never ours. It's saved on this Apple TV, so you only do this once."
                         : "Bring your own DashScope (Alibaba Cloud) key — generation is billed to your account, never ours.")
                        .font(.system(size: 24)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Key field — the only thing the user configures. A standard `SecureField` (via
                // `SecureishField`) bound to `$focusKey` so it becomes the focused first responder
                // on appear: that's what raises the tvOS keyboard and the nearby-iPhone option.
                // An API key is case-sensitive, so turn OFF autocapitalization and autocorrection
                // (applied to the wrapper here — they propagate to the inner SecureField/TextField).
                fieldCard(title: "API key", icon: "key.fill",
                          note: "Stored securely in this Apple TV's Keychain. We never log it or send it anywhere but DashScope.") {
                    VStack(alignment: .leading, spacing: 12) {
                        SecureishField(placeholder: "Paste your DashScope API key", text: $keyField, secure: true)
                            .focused($focusKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        // Continuity-keyboard hint. tvOS surfaces "type on a nearby iPhone" on its
                        // own once a text field starts editing — there's no API to trigger it — so
                        // we just nudge the user to begin editing and glance at their phone.
                        // VERIFY ON DEVICE: the nearby-iPhone Continuity prompt is system-provided
                        // and only appears on real hardware with an iCloud-paired iPhone nearby;
                        // it can't be confirmed in the simulator.
                        Label("Tip: a nearby iPhone signed in to your iCloud can type this for you — start editing this field and check your phone.",
                              systemImage: "iphone.gen3")
                            .font(.system(size: 19)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        // Keyboard-free alternative: upload the Alibaba "…apiKey-….csv" over Wi-Fi
                        // (the same LAN uploader used for books/covers) and let the app pull the key
                        // out automatically. Sits right next to the manual field so both paths are
                        // obviously available; the manual paste + "Test connection" still work.
                        HStack(spacing: 14) {
                            Text("or").font(.system(size: 19)).foregroundStyle(.secondary)
                            Button { showUpload = true } label: {
                                // Dark glyph/label (`Brand.onAccent`) on the bright cyan tint — a
                                // `.bordered` button filled with `Brand.accent` is too light for the
                                // default (light) label, so the text was invisible. Same rule applied
                                // to every accent/red-filled button below.
                                Label("Upload key file (.csv) over Wi-Fi", systemImage: "wifi")
                                    .foregroundStyle(Brand.onAccent)
                            }
                            .buttonStyle(.bordered).tint(Brand.accent)
                            .font(.system(size: 22, weight: .semibold))
                        }
                        .padding(.top, 4)
                    }
                }

                // Test connection + save
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 18) {
                        Button {
                            save()
                            test()
                        } label: {
                            // Prominent glass button is filled with the bright accent → dark label.
                            Label(testing ? "Testing…" : "Test connection",
                                  systemImage: testing ? "hourglass" : "antenna.radiowaves.left.and.right")
                                .foregroundStyle(Brand.onAccent)
                        }
                        .buttonStyle(.glassProminent).tint(Brand.accent)
                        .font(.system(size: 26, weight: .semibold))
                        .disabled(testing || keyEmpty)

                        Button {
                            save()
                            // First run: a successful save flips `isConfigured`, so the root swaps to
                            // the studio automatically (no relaunch). If the Keychain refused the
                            // write (e.g. the tvOS *simulator* without a keychain-access-group
                            // entitlement — VERIFY ON DEVICE that it persists), surface it instead of
                            // leaving the user stuck on this card with no feedback.
                            if firstRun {
                                if !apiKeys.isConfigured {
                                    testOK = false
                                    testResult = "Couldn't save the key to this device's Keychain. On a real Apple TV this persists; if you're on a simulator, that's expected."
                                }
                            } else {
                                dismiss()
                            }
                        } label: {
                            // Accent-tinted bordered button → dark label so it's legible on the fill.
                            Label(firstRun ? "Save & continue" : "Save", systemImage: "checkmark")
                                .foregroundStyle(Brand.onAccent)
                        }
                        .buttonStyle(.bordered).tint(Brand.accent)
                        .font(.system(size: 26, weight: .semibold))
                        .disabled(keyEmpty)
                    }

                    if let testResult {
                        Label(testResult, systemImage: testOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(testOK ? Brand.accent : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Test connection does a tiny one-word synthesis (\(CostEstimator.ttsEstimateString(numChars: 6))) on the default voice to confirm your key and endpoint work, then you're set.")
                        .font(.system(size: 19)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .focusSection()

                if !firstRun {
                    // Manage / remove the stored key (only in the settings sheet — never first-run).
                    Button(role: .destructive) {
                        apiKeys.clearKey()
                        keyField = ""
                        testResult = nil
                        dismiss()
                    } label: {
                        // Destructive bordered button fills bright red when focused — a dark label
                        // (`Brand.onAccent`) stays legible there, where the default light text washed out.
                        Label("Remove key from this Apple TV", systemImage: "trash")
                            .foregroundStyle(Brand.onAccent)
                    }
                    .buttonStyle(.bordered).tint(.red)
                    .font(.system(size: 22, weight: .semibold))
                    .padding(.top, 8)
                }
            }
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Layout.edgeH).padding(.top, 44).padding(.bottom, 80)
        }
        .background(firstRun ? AnyView(Color.clear) : AnyView(BackgroundBlooms()))
        // Wi-Fi key-file upload. On success the uploader has already stored the key (via
        // `applyFromCSV`), so `isConfigured` is true: reflect that here, then continue —
        // first-run is gated by the root `CreateView` (the card is replaced by the studio with no
        // relaunch), and the settings sheet dismisses itself back into the studio.
        .sheet(isPresented: $showUpload) {
            ApiKeyUploadView {
                keyField = apiKeys.apiKey                 // mirror the now-stored key into the field
                testOK = true
                testResult = "API key uploaded from your CSV. You're all set."
                if !firstRun { dismiss() }                // close the settings sheet back to the studio
            }
            .environment(apiKeys)
        }
        .onExitCommand { if !firstRun { dismiss() } }
        .onAppear {
            keyField = apiKeys.apiKey
            // Focus the key field on appear (next runloop tick, matching the pattern used elsewhere)
            // so tvOS raises the keyboard — and, with an iCloud-paired iPhone nearby, the Continuity
            // "type on your phone" prompt. The base URL is no longer user-facing; the client uses the
            // internal default (`ApiKeyStore.defaultBaseURL`).
            DispatchQueue.main.async { focusKey = true }
        }
    }

    private func save() {
        apiKeys.apiKey = keyField
        // Base URL is intentionally not exposed; `ApiKeyStore` keeps it pinned to the default
        // endpoint, which `DashScopeClient` resolves through `ttsURL`/`enrollmentURL`.
    }

    private func test() {
        testing = true
        testResult = nil
        Task {
            do {
                let client = DashScopeClient(store: apiKeys)
                let bytes = try await client.testConnection(voice: apiKeys.defaultVoiceId)
                testOK = true
                testResult = "Connected. DashScope returned \(bytes) bytes of audio — your key works."
            } catch {
                testOK = false
                testResult = (error as? DashScopeClient.DashScopeError)?.errorDescription
                    ?? error.localizedDescription
            }
            testing = false
        }
    }

    /// A titled card wrapper used for each setup field. Focusable as a whole so the remote can move
    /// to it and the focus engine scrolls it on screen (the field inside takes over on select).
    @ViewBuilder
    private func fieldCard<Content: View>(title: LocalizedStringKey, icon: String, note: LocalizedStringKey,
                                          @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: icon)
                .font(.system(size: 28, weight: .semibold)).foregroundStyle(.primary)
            content()
            Text(note).font(.system(size: 19)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 34).padding(.vertical, 26)
        .background(scheme.panelFill, in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
    }
}
