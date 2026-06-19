import SwiftUI

// MARK: - Bookmarks management (list of books → drill into one book's bookmarks)

/// A Settings card that lists the BOOKS the user has bookmarked — each row showing the title and
/// how many bookmarks it has. Clicking a book opens a dedicated screen (`BookBookmarksDetailView`)
/// for THAT book's bookmarks, where each can be deleted. This replaces the old inline dump (every
/// bookmark of every book listed at once), which was cramped and hard to navigate on the remote.
///
/// Why a drill-in (not jump-to-play from here): the Settings tab has no loaded `AudioController`
/// context to hand off to, and cross-tab navigation from here would be awkward, so this stays a
/// management surface — browse what you've saved and delete what you no longer want. (Opening a
/// bookmark to play still lives where it's natural: press-and-hold a library card, or the reader's
/// own bookmarks view.)
///
/// Built self-contained from public symbols so it doesn't depend on `SettingsView`'s private
/// `RowShell`. It mirrors the other cards' chrome (panel fill + hairline, `.focusSection()`) to
/// sit beside them.
struct BookmarksManagementSection: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(LibraryStore.self) private var library

    /// One book and its current bookmark count, recomputed on appear and after a detail screen
    /// closes so the list reflects the persisted state (a book whose last bookmark was deleted in
    /// the detail screen drops off here).
    private struct BookmarkedBook: Identifiable {
        let book: Book
        let count: Int
        var id: String { book.id }
    }
    @State private var books: [BookmarkedBook] = []
    /// The book whose detail screen is presented (nil = closed). Drives the drill-in sheet.
    @State private var openBook: Book?

    /// Total across all books, for the header count.
    private var totalCount: Int { books.reduce(0) { $0 + $1.count } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 24) {
                Label("Bookmarks", systemImage: "bookmark")
                    .font(.system(size: 30, weight: .semibold)).foregroundStyle(.primary)
                Spacer(minLength: 24)
                if totalCount > 0 {
                    Text("\(totalCount) bookmark\(totalCount == 1 ? "" : "s")")
                        .font(.system(size: 22, weight: .medium)).foregroundStyle(.secondary)
                }
            }

            if books.isEmpty {
                Text("Spots you bookmark while reading show up here, organized by book — pick a book to review and remove its bookmarks. Press and hold a book in your Library to open it at a bookmark.")
                    .font(.system(size: 22)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                // A focusable row per book: Select drills into that book's bookmarks screen.
                VStack(spacing: 12) {
                    ForEach(books) { entry in
                        BookmarkedBookRow(title: entry.book.title, count: entry.count) {
                            openBook = entry.book
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 34).padding(.vertical, 26)
        .background(scheme.panelFill, in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(scheme.hairline, lineWidth: 1))
        // One focus region so a DOWN press from the rows above lands on the first book row here
        // (matches StorageSection / the other cards).
        .focusSection()
        // Drill-in: a full-screen sheet for the chosen book's bookmarks (Back/Done dismisses),
        // matching how the app's other Settings screens present. Refresh on close so a book whose
        // last bookmark was deleted in there drops off this list.
        .sheet(item: $openBook, onDismiss: reload) { book in
            BookBookmarksDetailView(book: book)
        }
        .onAppear(perform: reload)
        // A restore (or a cross-device iCloud merge) posts this; refresh so newly-arrived or
        // removed bookmarks show up without leaving Settings.
        .onReceive(NotificationCenter.default.publisher(for: .readalongDataRestored)) { _ in reload() }
    }

    /// Rebuild the list of bookmarked books from the persisted store. Books with no bookmarks are
    /// dropped so only books the user has actually bookmarked appear.
    private func reload() {
        books = library.books.compactMap { book in
            let count = BookmarkStore.list(for: book.id).count
            return count == 0 ? nil : BookmarkedBook(book: book, count: count)
        }
    }
}

// MARK: - Row

/// One book in the management list: a big glass button (Select drills into that book's bookmarks)
/// showing the title and its bookmark count. Mirrors the glass control-fill rows used elsewhere in
/// Settings, with the accent focus ring + chevron cueing that it opens another screen.
private struct BookmarkedBookRow: View {
    let title: String
    let count: Int
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) { Color.clear }
            .buttonStyle(BookmarkedBookRowStyle(title: title, count: count))
            .accessibilityLabel("\(title), \(count) bookmark\(count == 1 ? "" : "s")")
            .accessibilityHint("Opens this book's bookmarks")
    }
}

private struct BookmarkedBookRowStyle: ButtonStyle {
    let title: String
    let count: Int
    func makeBody(configuration: Configuration) -> some View {
        Content(title: title, count: count, pressed: configuration.isPressed)
    }
    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let title: String
        let count: Int
        let pressed: Bool

        var body: some View {
            HStack(spacing: 18) {
                Image(systemName: "book.closed.fill")
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(Brand.accent2)
                Text(verbatim: title)
                    .font(.system(size: 25, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 16)
                Text("\(count) bookmark\(count == 1 ? "" : "s")")
                    .font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
            }
            .padding(.horizontal, 26).padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(scheme.controlFill, in: .rect(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22)
                .strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
            .scaleEffect(pressed ? 0.99 : (focused ? 1.015 : 1))
            .shadow(color: .black.opacity(focused ? 0.32 : 0), radius: 16, y: 6)
            .animation(Layout.focusSpring, value: focused)
            .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}
