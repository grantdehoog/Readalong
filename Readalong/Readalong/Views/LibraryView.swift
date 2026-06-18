import SwiftUI

struct LibraryView: View {
    @Environment(AudioController.self) private var c
    @Environment(LibraryStore.self) private var store
    let open: (Book) -> Void
    @State private var showImport = false

    private var currentBook: Book {
        c.book ?? store.books.first ?? Catalog.bundled[0]
    }

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 44) {
                header
                ContinuePanel(book: currentBook, open: open)
                librarySection
                Spacer(minLength: 0)
            }
            .padding(.horizontal, LibraryLayout.pageX)
            .padding(.top, LibraryLayout.pageTop)
            .padding(.bottom, LibraryLayout.pageBottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .sheet(isPresented: $showImport) { ImportView() }
        .onAppear { if launchArg("present") == "import" { showImport = true } }
    }

    private var header: some View {
        HStack(spacing: 16) {
            BrandMark(size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text("Readalong")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.primary)
                Text("Listen along while every line lights up")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 26) {
            Text("Your Library")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(.primary)

            HStack(alignment: .top, spacing: LibraryLayout.cardGap) {
                AddBookCard { showImport = true }
                ForEach(store.books.prefix(LibraryLayout.visibleBookLimit)) { book in
                    BookCard(book: book, open: open)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private enum LibraryLayout {
    static let pageX: CGFloat = 120
    static let pageTop: CGFloat = 124
    static let pageBottom: CGFloat = 60
    static let cardWidth: CGFloat = 176
    static let cardGap: CGFloat = 36
    static let visibleBookLimit = 6
}

// MARK: - Continue panel

private struct ContinuePanel: View {
    let book: Book
    let open: (Book) -> Void
    @Environment(AudioController.self) private var c

    var body: some View {
        Button { open(book) } label: {
            HStack(spacing: 32) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(book.title)
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(book.author)
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                    HeroModelChip(model: book.model)
                    Spacer(minLength: 14)
                    progressRow
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Label("Resume", systemImage: "play.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(Brand.onAccent)
                        .padding(.horizontal, 26)
                        .frame(height: 56)
                        .background(Brand.accent, in: .capsule)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                CoverView(book: book, width: 152, flat: true)
            }
            .padding(28)
            .frame(maxWidth: .infinity, minHeight: 290, maxHeight: 290, alignment: .leading)
            .background(panelBackground)
            .clipShape(.rect(cornerRadius: 32))
            .overlay(
                RoundedRectangle(cornerRadius: 32)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 1.2)
            )
        }
        .buttonStyle(ContinuePanelStyle())
        .accessibilityLabel("Resume \(book.title)")
    }

    private var panelBackground: some ShapeStyle {
        LinearGradient(
            colors: [book.accent.opacity(0.34), Color.black.opacity(0.88), Color(hex: 0x101820).opacity(0.82)],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    private var progressRow: some View {
        VStack(alignment: .leading, spacing: 7) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22)).frame(height: 7)
                    Capsule().fill(Brand.accent)
                        .frame(width: max(8, geo.size.width * c.progress), height: 7)
                }
            }
            .frame(height: 7)
            HStack {
                Text(formatTime(c.currentTime))
                Spacer()
                Text(formatTime(book.totalDuration))
            }
            .font(.system(size: 18, weight: .medium, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.7))
        }
    }
}

private struct ContinuePanelStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ContinuePanelContent(content: configuration.label, pressed: configuration.isPressed)
    }

    private struct ContinuePanelContent<Content: View>: View {
        @Environment(\.isFocused) private var focused
        let content: Content
        let pressed: Bool

        var body: some View {
            content
                .scaleEffect(pressed ? 0.99 : 1)
                .overlay(
                    RoundedRectangle(cornerRadius: 28)
                        .strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4)
                )
                .shadow(color: Brand.accent.opacity(focused ? 0.28 : 0), radius: 22, y: 8)
                .animation(Layout.focusSpring, value: focused)
                .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}

private struct HeroModelChip: View {
    let model: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.system(size: 17, weight: .semibold))
            Text(model)
                .font(.system(size: 19, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(.white.opacity(0.10), in: .capsule)
        .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
    }
}

// MARK: - Add book card

private struct AddBookCard: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(AddBookStyle())
    }

    private struct AddBookStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            AddBookContent(pressed: configuration.isPressed)
        }

        private struct AddBookContent: View {
            @Environment(\.colorScheme) private var scheme
            @Environment(\.isFocused) private var focused
            let pressed: Bool

            var body: some View {
                VStack(alignment: .leading, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20)
                            .fill(scheme.controlFill)
                        RoundedRectangle(cornerRadius: 20)
                            .strokeBorder(
                                focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary.opacity(0.72)),
                                style: StrokeStyle(lineWidth: focused ? 4 : 2.5, dash: [10, 8])
                            )
                        VStack(spacing: 10) {
                            Image(systemName: "plus")
                                .font(.system(size: 40, weight: .semibold))
                            Text("Add Book")
                                .font(.system(size: 20, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                    }
                    .frame(width: LibraryLayout.cardWidth, height: LibraryLayout.cardWidth * 1.42)
                    Text("Upload over Wi-Fi")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: LibraryLayout.cardWidth, alignment: .leading)
                }
                .scaleEffect(pressed ? 0.99 : 1)
                .shadow(color: Brand.accent.opacity(focused ? 0.28 : 0), radius: 18, y: 8)
                .animation(Layout.focusSpring, value: focused)
                .animation(.easeOut(duration: 0.12), value: pressed)
            }
        }
    }
}

// MARK: - Book card

private struct BookCard: View {
    @Environment(LibraryStore.self) private var store
    let book: Book
    let open: (Book) -> Void

    var body: some View {
        let button = Button { open(book) } label: { Color.clear }
            .buttonStyle(BookCardStyle(book: book))

        if book.isImported {
            button.contextMenu {
                Button(role: .destructive) { store.removeImported(book) } label: {
                    Label("Remove from Library", systemImage: "trash")
                }
            }
        } else {
            button
        }
    }
}

private struct BookCardStyle: ButtonStyle {
    let book: Book

    func makeBody(configuration: Configuration) -> some View {
        CardContent(book: book, pressed: configuration.isPressed)
    }

    private struct CardContent: View {
        let book: Book
        let pressed: Bool
        @Environment(\.isFocused) private var focused

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 7) {
                    ReadalongTag(size: 12)
                    CoverView(book: book, width: LibraryLayout.cardWidth, corner: 20, flat: true)
                        .overlay(
                            RoundedRectangle(cornerRadius: 20)
                                .strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4)
                        )
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(book.title)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(book.author)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(book.hasChapters ? "\(book.chapters.count) chapters" : book.voice)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(book.accent.opacity(0.95))
                        .lineLimit(1)
                }
                .frame(width: LibraryLayout.cardWidth, alignment: .leading)
            }
            .scaleEffect(pressed ? 0.99 : 1)
            .shadow(color: .black.opacity(focused ? 0.32 : 0), radius: 18, y: 8)
            .shadow(color: book.accent.opacity(focused ? 0.20 : 0), radius: 24)
            .animation(Layout.focusSpring, value: focused)
            .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}
