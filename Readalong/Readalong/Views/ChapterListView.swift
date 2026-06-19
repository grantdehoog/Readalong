import SwiftUI

/// All-chapters list (press-and-hold the reader's chapter pill). Each row shows the chapter
/// title, its duration, and how many bookmarks live in it; Select jumps straight to that
/// chapter. Presented as a `.sheet`, matching the app's other sheets — `BackgroundBlooms`,
/// Back-to-dismiss, glass rows, our own accent focus ring (no system focus card).
struct ChapterListView: View {
    @Environment(AudioController.self) private var c
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            BackgroundBlooms()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    if let book = c.book {
                        VStack(spacing: 14) {
                            ForEach(Array(book.chapters.enumerated()), id: \.element.id) { idx, ch in
                                ChapterRow(
                                    number: idx + 1,
                                    title: c.chapterTitle(forChapter: idx),
                                    duration: ch.duration,
                                    bookmarkCount: c.bookmarkCount(forChapter: idx),
                                    isCurrent: idx == c.chapterIndex,
                                    onJump: { c.jumpToChapter(idx); dismiss() })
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
            Text("Chapters").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
            Text(c.book.map { String(localized: "\($0.chapters.count) chapters in “\($0.title)”") } ?? String(localized: "Chapters"))
                .font(.system(size: 26)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.bottom, 8)
    }
}

// MARK: - Row

private struct ChapterRow: View {
    let number: Int
    let title: String
    let duration: Double
    let bookmarkCount: Int
    let isCurrent: Bool
    let onJump: () -> Void

    var body: some View {
        Button(action: onJump) { Color.clear }
            .buttonStyle(ChapterRowStyle(number: number, title: title, duration: duration,
                                         bookmarkCount: bookmarkCount, isCurrent: isCurrent))
    }
}

/// Custom row button style: a glass card with the chapter number, title, duration, and a
/// bookmark count (when any), a "now playing" mark on the current chapter, and a jump chevron.
/// No system focus card so Select fires in one press (consistent with the other custom styles).
private struct ChapterRowStyle: ButtonStyle {
    let number: Int
    let title: String
    let duration: Double
    let bookmarkCount: Int
    let isCurrent: Bool

    func makeBody(configuration: Configuration) -> some View {
        Content(number: number, title: title, duration: duration, bookmarkCount: bookmarkCount,
                isCurrent: isCurrent, pressed: configuration.isPressed)
    }

    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let number: Int
        let title: String
        let duration: Double
        let bookmarkCount: Int
        let isCurrent: Bool
        let pressed: Bool

        var body: some View {
            HStack(spacing: 18) {
                // The current chapter gets a speaker glyph + accent tint; others a plain number.
                Image(systemName: isCurrent ? "speaker.wave.2.fill" : "\(number).circle")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(isCurrent ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 24, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                    HStack(spacing: 14) {
                        Label(formatTime(duration), systemImage: "clock")
                            .font(.system(size: 19, weight: .medium, design: .rounded)).monospacedDigit()
                            .foregroundStyle(.secondary)
                        if bookmarkCount > 0 {
                            Label("\(bookmarkCount)", systemImage: "bookmark.fill")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(Brand.accent2)
                        }
                    }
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
            .accessibilityLabel("\(title), \(formatTime(duration))"
                + (bookmarkCount > 0 ? ", \(bookmarkCount) bookmarks" : "")
                + (isCurrent ? ", now playing" : ""))
            .accessibilityHint("Jump to this chapter")
        }
    }
}
