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

        switch launchArg("screen") {
        case "reader":              _tab = State(initialValue: 1)
        case "settings", "about":   _tab = State(initialValue: 2)
        default:                    _tab = State(initialValue: 0)
        }
    }

    var body: some View {
        TabView(selection: $tab) {
            LibraryView(open: open)
                .tabItem { Label("Library", systemImage: "books.vertical.fill") }
                .tag(0)

            ReaderView()
                .tabItem { Label("Now Reading", systemImage: "text.book.closed.fill") }
                .tag(1)

            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                .tag(2)
        }
        .environment(controller)
        .environment(theme)
        .environment(library)
        .preferredColorScheme(theme.colorScheme)
        .onChange(of: scenePhase) { _, phase in
            // tvOS evicts backgrounded apps aggressively — checkpoint on the way out.
            if phase != .active { controller.saveProgress() }
        }
    }

    private func open(_ book: Book) {
        // Resume this book where it was left off (each book remembers its own spot).
        let e = ProgressStore.entry(for: book.id)
        controller.load(book, chapterIndex: e?.chapter ?? 0, autoplay: false, startAt: e?.time ?? 0)
        controller.saveProgress()   // mark it as the most-recently opened book
        tab = 1
    }
}
