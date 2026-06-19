import SwiftUI

/// Per-book bookmarks sheet, opened by press-and-holding a library card ("Bookmarks").
/// Lists that book's saved spots (chapter + timestamp, ordered) and opens the book AT the
/// chosen bookmark via the `onOpen` callback. Unlike `BookmarksView` (which drives the
/// *currently playing* book through `AudioController`), this works for ANY library book from
/// its persisted `BookmarkStore` entries, so no book has to be loaded to browse its bookmarks.
///
/// Reuses the look of the existing bookmark UI: `BackgroundBlooms`, Back-to-dismiss, glass
/// jump-rows with the accent focus ring.
struct LibraryBookmarksView: View {
    @Environment(\.dismiss) private var dismiss
    let book: Book
    /// Called with the chosen bookmark; the library seeds the resume point and opens the book.
    let onOpen: (BookmarkStore.Bookmark) -> Void

    /// Read once on appear (and after a delete) so the list reflects the persisted bookmarks.
    @State private var marks: [BookmarkStore.Bookmark] = []

    var body: some View {
        ZStack {
            BackgroundBlooms()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    if marks.isEmpty {
                        // Deleting the last bookmark here empties the list live — show a tidy note.
                        Label("No bookmarks", systemImage: "bookmark")
                            .font(.system(size: 26, weight: .medium)).foregroundStyle(.secondary)
                            .padding(.top, 8)
                    } else {
                        VStack(spacing: 14) {
                            ForEach(marks) { mark in
                                LibraryBookmarkRow(
                                    chapter: chapterTitle(mark.chapter),
                                    time: mark.time,
                                    onJump: { onOpen(mark); dismiss() },
                                    onDelete: { delete(mark) })
                            }
                        }
                        .focusSection()
                    }
                }
                .frame(maxWidth: 1320, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Layout.edgeH).padding(.top, 50).padding(.bottom, 70)
            }
        }
        .onExitCommand { dismiss() }
        .onAppear { marks = BookmarkStore.list(for: book.id) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bookmarks").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
            Text("Saved spots in “\(book.title)”")
                .font(.system(size: 26)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.bottom, 8)
    }

    /// The chapter's title for display (falls back to a numbered label if the index is stale,
    /// e.g. a bookmark left over from an older import).
    private func chapterTitle(_ chapter: Int) -> String {
        book.chapters.indices.contains(chapter) ? book.chapters[chapter].title : "Chapter \(chapter + 1)"
    }

    private func delete(_ mark: BookmarkStore.Bookmark) {
        BookmarkStore.remove(bookId: book.id, chapter: mark.chapter, time: mark.time)
        marks = BookmarkStore.list(for: book.id)
    }
}

// MARK: - Row

/// One bookmark: a big glass jump-button (Select opens the book there) + a delete button.
/// Mirrors `BookmarksView`'s row chrome so the two bookmark surfaces look identical.
private struct LibraryBookmarkRow: View {
    let chapter: String
    let time: Double
    let onJump: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 18) {
            Button(action: onJump) { Color.clear }
                .buttonStyle(LibraryJumpRowStyle(chapter: chapter, time: time))
            IconGlassButton(system: "trash", label: "Delete") { onDelete() }
        }
    }
}

private struct LibraryJumpRowStyle: ButtonStyle {
    let chapter: String
    let time: Double

    func makeBody(configuration: Configuration) -> some View {
        Content(chapter: chapter, time: time, pressed: configuration.isPressed)
    }

    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let chapter: String
        let time: Double
        let pressed: Bool

        var body: some View {
            HStack(spacing: 18) {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(Brand.accent2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(chapter)
                        .font(.system(size: 24, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                    Text(formatTime(time))
                        .font(.system(size: 19, weight: .medium, design: .rounded)).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 28, weight: .semibold))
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
            .accessibilityLabel("Open at bookmark in \(chapter) at \(formatTime(time))")
        }
    }
}
