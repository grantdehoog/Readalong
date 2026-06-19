import SwiftUI

@main
struct ReadalongApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var controller: AudioController
    @State private var theme: ThemeManager
    @State private var library: LibraryStore
    @State private var tab: Int
    /// Owns book generation at the app level so it survives the Create-a-Book sheet being dismissed
    /// (and the Create tab being left) — see `GenerationCoordinator`. Injected into the environment
    /// below; the completion toast is observed app-wide here.
    @State private var generation = GenerationCoordinator()
    /// The current completion toast (top-right), set when a chapter/book finishes generating and
    /// auto-cleared after a few seconds. nil → no toast.
    @State private var toast: GenerationCoordinator.Payload?
    /// Cancels the auto-dismiss timer for the current toast when a new one replaces it.
    @State private var toastDismiss: DispatchWorkItem?

    init() {
        let lib = LibraryStore()
        let ac = AudioController()

        // Deep-link launch args (the screenshot harness) take precedence. Otherwise
        // resume the last saved spot; on a clean first launch fall back to the first book.
        if launchArg("book") != nil || launchArg("time") != nil {
            let book = lib.books.first { $0.id == (launchArg("book") ?? "") } ?? Catalog.bundled[0]
            let t = Double(launchArg("time") ?? "") ?? 0
            let chap = Int(launchArg("chapter") ?? "") ?? 0
            ac.load(book, chapterIndex: chap, autoplay: launchArg("playing") == "1", startAt: t)
        } else if let r = ProgressStore.lastResume(in: lib.books) {
            ac.load(r.book, chapterIndex: r.chapter, autoplay: false, startAt: r.time)
        } else {
            ac.load(Catalog.bundled[0], autoplay: false, startAt: 0)
        }

        _controller = State(initialValue: ac)
        _library = State(initialValue: lib)

        let mode: ThemeMode = (launchArg("theme") == "light") ? .light : .dark
        _theme = State(initialValue: ThemeManager(mode))

        // Launch-arg → tab is keyed on the STABLE `.tag()` value, not the declaration order, so the
        // mapping below stays correct even though Create is now declared before Settings in the bar
        // (Create keeps tag 3, Settings keeps tag 2).
        switch launchArg("screen") {
        case "reader":              _tab = State(initialValue: 1)
        case "settings", "about":   _tab = State(initialValue: 2)
        case "create":              _tab = State(initialValue: 3)
        default:                    _tab = State(initialValue: 0)
        }
    }

    var body: some View {
        // Visual tab order is Library, Reading, Create, Settings. The `.tag()` values are the stable
        // identity used by `$tab`/the launch-arg mapping (Create = 3, Settings = 2); they intentionally
        // do NOT match declaration order, so Create can sit before Settings without touching that map.
        TabView(selection: $tab) {
            LibraryView(open: { book, resumeAt in open(book, resumeAt: resumeAt) })
                .tabItem { Label("Library", systemImage: "books.vertical.fill") }
                .tag(0)

            ReaderView()
                .tabItem { Label("Reading", systemImage: "text.book.closed.fill") }
                .tag(1)

            CreateView()
                .tabItem { Label("Create", systemImage: "wand.and.stars") }
                .tag(3)

            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                .tag(2)
        }
        .environment(controller)
        .environment(theme)
        .environment(library)
        .environment(generation)
        // App-wide completion toast (top-right) — shows regardless of the current tab, so the user
        // gets the "✓ … has been created" pop-up even after leaving the Create scene (task 5).
        .overlay(alignment: .topTrailing) {
            if let toast {
                GenerationToast(payload: toast,
                                onOpen: { openFinishedBook(toast) },
                                onDismiss: { dismissToast() })
                    .padding(.top, 40).padding(.trailing, 40)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(10)
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: toast)
        // Post → show toast. Observed here (not in the sheet) so it survives the sheet/tab.
        .onReceive(NotificationCenter.default.publisher(for: GenerationCoordinator.bookGenerationFinished)) { note in
            if let payload = note.userInfo?[GenerationCoordinator.payloadKey] as? GenerationCoordinator.Payload {
                showToast(payload)
            }
        }
        .preferredColorScheme(theme.colorScheme)
        // Live language switch: the chosen language drives BOTH the catalog redirect (LanguageBundle,
        // installed by ThemeManager) AND the SwiftUI locale here, which governs date/number
        // formatting and text-direction inference (RTL). Re-keying the whole tree on the language
        // token forces every `Text`/`String(localized:)` to re-resolve in the new language with no
        // relaunch. `\.locale == nil` would be invalid, so System falls back to the device locale.
        .environment(\.locale, theme.appLanguage.localeIdentifier.map(Locale.init) ?? Locale.current)
        .id(theme.languageToken)
        .onChange(of: scenePhase) { _, phase in
            // tvOS evicts backgrounded apps aggressively — checkpoint on the way out.
            if phase != .active { controller.saveProgress() }
        }
    }

    /// Open `book` in the reader. By default it resumes where the book was left off (each book
    /// remembers its own spot). `resumeAt` overrides that with an explicit chapter+time — used by
    /// the per-book bookmarks sheet to jump straight to a saved spot WITHOUT clobbering the book's
    /// real saved progress (we land there for this session but leave `bookProgress.v1` untouched
    /// until the user actually listens past it).
    private func open(_ book: Book, resumeAt: (chapter: Int, time: Double)? = nil) {
        if let target = resumeAt {
            // Jump to the bookmark, but DON'T persist it as the resume point here — that would
            // erase where the user actually was. saveProgress() is intentionally skipped; normal
            // playback will checkpoint from the bookmark onward if they keep listening.
            controller.load(book, chapterIndex: target.chapter, autoplay: false, startAt: target.time)
            tab = 1
            return
        }
        let e = ProgressStore.entry(for: book.id)
        controller.load(book, chapterIndex: e?.chapter ?? 0, autoplay: false, startAt: e?.time ?? 0)
        controller.saveProgress()   // mark it as the most-recently opened book
        tab = 1
    }

    // MARK: - Completion toast (task 5)

    /// Show the completion toast and schedule its auto-dismiss (a few seconds). Replacing an existing
    /// toast cancels its timer first.
    private func showToast(_ payload: GenerationCoordinator.Payload) {
        toastDismiss?.cancel()
        toast = payload
        let work = DispatchWorkItem { dismissToast() }
        toastDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func dismissToast() {
        toastDismiss?.cancel()
        toastDismiss = nil
        toast = nil
    }

    /// Tapping the toast opens the finished book in the reader/Library. Reloads first so a
    /// just-written book is resolvable, then routes through `open` (resumes its own saved spot).
    private func openFinishedBook(_ payload: GenerationCoordinator.Payload) {
        dismissToast()
        library.reload()
        if let book = library.books.first(where: { $0.id == payload.bookId }) {
            open(book)
        } else {
            tab = 0   // fall back to the Library tab so the user can find it
        }
    }
}

// MARK: - Generation completion toast view

/// The top-right "✓ … is ready / has been created" pop-up (task 5). Glass card, tappable to open the
/// finished book, with a small dismiss control. Lightweight and non-blocking: it's an overlay that
/// auto-dismisses (see `RootView.showToast`).
private struct GenerationToast: View {
    @Environment(\.colorScheme) private var scheme
    let payload: GenerationCoordinator.Payload
    let onOpen: () -> Void
    let onDismiss: () -> Void

    /// "✓ East of Eden by John Steinbeck has been created" (whole book) or
    /// "✓ Chapter 2 of East of Eden is ready" (one chapter).
    private var message: String {
        if payload.wholeBookDone {
            return "“\(payload.title)” by \(payload.author) has been created"
        }
        let chapter = payload.chapterTitle.isEmpty ? "A chapter" : payload.chapterTitle
        return "\(chapter) of “\(payload.title)” is ready"
    }

    var body: some View {
        // Two sibling focusable controls (NOT overlapping, so the remote can reach both): the content
        // area opens the book, the trailing X dismisses. Both lift on focus via their button styles.
        HStack(spacing: 14) {
            Button { onOpen() } label: {
                HStack(spacing: 16) {
                    Image(systemName: payload.wholeBookDone ? "checkmark.seal.fill" : "checkmark.circle.fill")
                        .font(.system(size: 30, weight: .semibold)).foregroundStyle(Brand.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(payload.wholeBookDone ? "Book created" : "Chapter ready")
                            .font(.system(size: 18, weight: .bold)).tracking(0.5).foregroundStyle(.secondary)
                        Text(verbatim: message)
                            .font(.system(size: 22, weight: .semibold)).foregroundStyle(.primary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Text("Open it in your Library")
                            .font(.system(size: 16)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 440, alignment: .leading)
                }
            }
            .buttonStyle(ToastOpenStyle())
            .accessibilityLabel(Text(verbatim: message))
            .accessibilityHint(Text("Opens the book"))

            // Explicit dismiss, focusable so the remote can reach it without opening the book.
            IconGlassButton(system: "xmark", enabled: true) { onDismiss() }
        }
        .padding(.horizontal, 22).padding(.vertical, 18)
        .background(scheme.panelFill, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(Brand.accent.opacity(0.6), lineWidth: 1.5))
        .shadow(color: .black.opacity(0.4), radius: 24, y: 10)
        .frame(maxWidth: 660)
    }
}

/// Button style for the toast's "open" area: a subtle focus highlight (the toast already has its own
/// glass background, so this just adds the accent ring + a small lift when focused).
private struct ToastOpenStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Content(pressed: configuration.isPressed) { configuration.label }
    }
    private struct Content<Label: View>: View {
        @Environment(\.isFocused) private var focused
        let pressed: Bool
        @ViewBuilder let label: () -> Label
        var body: some View {
            label()
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Brand.accent.opacity(focused ? 0.16 : 0), in: .rect(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 3))
                .scaleEffect(focused ? 1.02 : 1)
                .animation(Layout.focusSpring, value: focused)
        }
    }
}
