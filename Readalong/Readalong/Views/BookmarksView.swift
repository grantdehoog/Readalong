import SwiftUI

/// Bookmarks list (roadmap small-feature #6 polish): every bookmark in the current book, with
/// its chapter + timestamp, select-to-jump, and a delete action. Presented as a `.sheet` from
/// the transport's bookmarks button (shown only when the book has bookmarks), matching the app's
/// other sheets — `BackgroundBlooms`, Back-to-dismiss, glass rows.
struct BookmarksView: View {
    @Environment(AudioController.self) private var c
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            BackgroundBlooms()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    if c.bookmarks.isEmpty {
                        // The button that opens this is hidden when there are no bookmarks, but
                        // deleting the last one here empties the list live — show a tidy message.
                        empty
                    } else {
                        VStack(spacing: 14) {
                            ForEach(c.bookmarks) { mark in
                                BookmarkRow(
                                    chapter: c.chapterTitle(forChapter: mark.chapter),
                                    time: mark.time,
                                    onJump: { c.jump(to: mark); dismiss() },
                                    onDelete: { c.removeBookmark(mark) })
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
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bookmarks").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
            Text(c.book.map { String(localized: "Saved spots in “\($0.title)”") } ?? String(localized: "Saved spots"))
                .font(.system(size: 26)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.bottom, 8)
    }

    private var empty: some View {
        Label("No bookmarks yet", systemImage: "bookmark")
            .font(.system(size: 26, weight: .medium)).foregroundStyle(.secondary)
            .padding(.top, 8)
    }
}

// MARK: - Row

private struct BookmarkRow: View {
    @Environment(\.colorScheme) private var scheme
    let chapter: String
    let time: Double
    let onJump: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 18) {
            // The whole left side is one big button → Select jumps to the bookmark.
            Button(action: onJump) { Color.clear }
                .buttonStyle(JumpRowStyle(chapter: chapter, time: time))
            IconGlassButton(system: "trash", label: "Delete") { onDelete() }
        }
    }
}

/// Custom row button style: a glass card naming the chapter + timestamp, with a bookmark glyph
/// and a "jump" chevron, lit with the app's accent focus ring. No system focus card so Select
/// fires in one press (consistent with the reader's custom button styles).
private struct JumpRowStyle: ButtonStyle {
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
            .accessibilityLabel("Jump to bookmark in \(chapter) at \(formatTime(time))")
        }
    }
}
