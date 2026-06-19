import SwiftUI

// MARK: - Per-book bookmarks detail (drill-in from Settings → Bookmarks)

/// A dedicated screen for ONE book's bookmarks, opened from the Settings → Bookmarks list when
/// the user clicks into a book. Shows that book's saved spots (chapter title + timestamp) as a
/// clean, scrollable list where each spot can be deleted. Back/Done dismisses to Settings.
///
/// Why view + delete (not "jump to play"): the cross-tab handoff that the Library's bookmark
/// sheet uses lives in `RootView` (it owns the `tab` binding and the `AudioController.load` call).
/// Settings has no access to that binding, and there's no "open the reader" notification to post
/// into, so a jump from here would be fragile. This stays a management surface — prune the spots
/// you no longer want — while opening a bookmark to *play* still lives where it's natural
/// (press-and-hold a Library card, or the reader's own bookmarks view).
///
/// Scrolling on tvOS: the remote can't scroll a plain text `ScrollView`, so each bookmark is its
/// OWN focusable card. Pressing up/down moves focus card-to-card and the focus engine auto-scrolls
/// to keep the focused one on screen — the same reliable pattern the Legal screen uses. Built
/// self-contained from public symbols (`BackgroundBlooms`, `IconGlassButton`, `Brand`, `formatTime`).
struct BookBookmarksDetailView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let book: Book

    /// Read once on appear and re-read after every delete so the list reflects the persisted
    /// bookmarks live (deleting the last one empties the screen).
    @State private var marks: [BookmarkStore.Bookmark] = []
    /// Drives focus into the first bookmark on appear (not the Done button) so up/down scrolls the
    /// list immediately — mirrors the Legal screen.
    @FocusState private var focusedRow: Int?

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 22) {
                header

                if marks.isEmpty {
                    // Deleting the last bookmark here empties the list live — show a tidy note in a
                    // panel so the screen doesn't look broken before Back is pressed.
                    Label("No bookmarks", systemImage: "bookmark")
                        .font(.system(size: 28, weight: .medium)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(scheme.panelFill, in: .rect(cornerRadius: 32))
                        .overlay(RoundedRectangle(cornerRadius: 32).strokeBorder(scheme.hairline, lineWidth: 1))
                } else {
                    ScrollView {
                        VStack(spacing: 14) {
                            ForEach(Array(marks.enumerated()), id: \.element.id) { i, mark in
                                BookmarkDetailRow(
                                    chapter: chapterTitle(mark.chapter),
                                    time: mark.time,
                                    onDelete: { delete(mark) })
                                    .focused($focusedRow, equals: i)
                            }
                        }
                        .padding(28)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(scheme.panelFill, in: .rect(cornerRadius: 32))
                    .overlay(RoundedRectangle(cornerRadius: 32).strokeBorder(scheme.hairline, lineWidth: 1))
                }

                HStack(spacing: 16) {
                    Text("Swipe up/down to browse · press Menu to close")
                        .font(.system(size: 20)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(.glassProminent).tint(Brand.accent)
                        .font(.system(size: 28, weight: .semibold))
                }
            }
            .padding(70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onExitCommand { dismiss() }            // Back closes the sheet
        .onAppear {
            marks = BookmarkStore.list(for: book.id)
            // Land focus on the first bookmark so up/down scrolls the list straight away.
            if !marks.isEmpty { DispatchQueue.main.async { focusedRow = 0 } }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bookmarks").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
            Text("Saved spots in “\(book.title)”")
                .font(.system(size: 26)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.bottom, 8)
    }

    /// The chapter's title for display (falls back to a numbered label if the saved index is stale,
    /// e.g. a bookmark left over from an older import) — same rule as LibraryBookmarksView.
    private func chapterTitle(_ chapter: Int) -> String {
        book.chapters.indices.contains(chapter) ? book.chapters[chapter].title : "Chapter \(chapter + 1)"
    }

    private func delete(_ mark: BookmarkStore.Bookmark) {
        BookmarkStore.remove(bookId: book.id, chapter: mark.chapter, time: mark.time)
        marks = BookmarkStore.list(for: book.id)
    }
}

// MARK: - Row

/// One bookmark as a focusable card: chapter + timestamp on the left, a Delete button on the
/// right. The whole card is focusable so the tvOS focus engine auto-scrolls the list to keep it on
/// screen (the Delete button is reachable as a nested focus target once the card is highlighted).
/// Shows a subtle accent fill/ring when focused so you can see where you are — matching the glass
/// rows used across the bookmark surfaces.
private struct BookmarkDetailRow: View {
    @Environment(\.isFocused) private var focused
    @Environment(\.colorScheme) private var scheme
    let chapter: String
    let time: Double
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 18) {
            Image(systemName: "bookmark.fill")
                .font(.system(size: 26, weight: .semibold)).foregroundStyle(Brand.accent2)
            VStack(alignment: .leading, spacing: 4) {
                Text(chapter)
                    .font(.system(size: 25, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(formatTime(time))
                    .font(.system(size: 20, weight: .medium, design: .rounded)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 16)
            IconGlassButton(system: "trash", label: "Delete") { onDelete() }
        }
        .padding(.horizontal, 26).padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(focused ? Brand.accent.opacity(scheme.isDark ? 0.16 : 0.12) : scheme.controlFill,
                    in: .rect(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22)
            .strokeBorder(focused ? Brand.accent : .clear, lineWidth: 3))
        .animation(.easeOut(duration: 0.15), value: focused)
        // Card itself is focusable (so the focus engine scrolls to it); the nested Delete button
        // stays separately focusable to actually remove the spot.
        .focusable()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Bookmark in \(chapter) at \(formatTime(time))")
    }
}
