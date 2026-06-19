import SwiftUI

struct ReaderView: View {
    @Environment(AudioController.self) private var c
    @Environment(ThemeManager.self) private var settings
    @State private var immersive = false
    @State private var cursor = 0           // focused/browsed line
    @State private var browsing = false     // user moved the cursor away from playback
    @State private var lastTextSelect: Date?   // double-click detection on the text
    @FocusState private var focus: ReaderControl?   // normal reader (text + transport)

    private var highlightIndex: Int {
        (focus == .text && browsing) ? cursor : c.activeIndex
    }

    var body: some View {
        ZStack {
            BackgroundBlooms()
            if c.book != nil {
                normalReader
            } else {
                ContentUnavailableView("Nothing playing", systemImage: "text.book.closed",
                                       description: Text("Choose a book from your Library."))
            }
        }
        .onChange(of: c.activeIndex) { _, i in
            if focus == .text && !browsing { cursor = i }
        }
        .onChange(of: focus) { _, f in
            if f == .text { cursor = max(0, c.activeIndex); browsing = false }
        }
        // Focus mode is a full-screen cover, so the tab bar (Library / Reading / Settings) is
        // gone entirely while reading — you can't drift up into it. Back exits it (issues #1/#2).
        .fullScreenCover(isPresented: $immersive) {
            FocusModeView(cursor: $cursor, browsing: $browsing,
                          fontScale: settings.fontScale, fontFamily: settings.readingFont,
                          onExit: exitFocusMode)
        }
        .onAppear {
            if launchArg("immersive") == "1" {
                if let cur = Int(launchArg("cursor") ?? "") {
                    cursor = max(0, min(c.lines.count - 1, cur)); browsing = true
                } else {
                    cursor = max(0, c.activeIndex); browsing = false
                }
                immersive = true
            }
        }
    }

    // MARK: normal

    private var normalReader: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 850
            VStack(spacing: compact ? 16 : 22) {
                HStack(alignment: .center, spacing: compact ? 34 : 46) {
                    if let book = c.book {
                        CoverColumn(book: book, compact: compact, focus: $focus)
                    }
                    textPanel
                }
                .padding(.horizontal, Layout.edgeH)
                .padding(.top, compact ? 22 : 34)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                TransportBar(focus: $focus, onExpand: enterFocusMode)
                    .padding(.horizontal, Layout.edgeH)
                    .padding(.bottom, compact ? 6 : 10)
            }
        }
    }

    // Same-size, in-place reading: swipe up from the controls to focus the text, then
    // read ahead with up/down without leaving the layout. A single Select jumps playback
    // to the chosen line. Menu (or left/right) steps back to the controls.
    //
    // This is a Button with a fully custom ButtonStyle (no system focus card / scale /
    // background) so Select fires in ONE press and up/down are captured for line scroll.
    private var textPanel: some View {
        Button(action: handleTextSelect) {
            ReadingPanel(immersive: false, fontScale: settings.fontScale,
                         fontFamily: settings.readingFont, highlightIndex: highlightIndex)
        }
        .buttonStyle(ReadingPanelStyle(hint: { AnyView(sameSizeHint) }))
        .focusEffectDisabled()           // belt-and-suspenders: kill any residual focus halo
        .focused($focus, equals: .text)
        .onMoveCommand { dir in
            switch dir {
            case .up:    browsing = true; cursor = max(0, cursor - 1)
            case .down:  browsing = true; cursor = min(c.lines.count - 1, cursor + 1)
            case .left, .right: browsing = false; focus = .play
            default: break
            }
        }
        .onExitCommand { browsing = false; focus = .play }
        .onPlayPauseCommand { c.toggle() }
    }

    private var sameSizeHint: some View {
        HStack(spacing: 22) {
            Label("Scroll", systemImage: "arrow.up.arrow.down")
            Label("Jump to line", systemImage: "play.circle")
            Label("Double-click: Focus", systemImage: "rectangle.expand.diagonal")
        }
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20).padding(.vertical, 9)
        .glassEffect(.regular, in: .capsule)
        .padding(.top, 8)
    }

    // MARK: actions

    private func enterFocusMode() {
        if !browsing { cursor = max(0, c.activeIndex) }   // keep a browsed cursor; else start at playback
        immersive = true
    }
    private func exitFocusMode() { immersive = false; focus = .play }

    /// Normal text: a single Select jumps playback to the line; a quick second Select
    /// (double-click) opens the expanded Focus mode (issue #3).
    private func handleTextSelect() {
        let now = Date()
        if let last = lastTextSelect, now.timeIntervalSince(last) < 0.4 {
            lastTextSelect = nil
            enterFocusMode()
        } else {
            lastTextSelect = now
            seekToCursor()
        }
    }

    private func seekToCursor() {
        guard c.lines.indices.contains(cursor) else { return }
        c.seek(to: c.lines[cursor].start)
        c.play()
        browsing = false
    }
}

// MARK: - Focus mode (full-screen, distraction-free line reader)

/// Presented as a full-screen cover so the tab bar disappears entirely while reading.
/// Up/down scroll lines, a single Select jumps playback to the highlighted line, and the
/// Back button (or a left/right swipe) exits to the normal view.
private struct FocusModeView: View {
    @Environment(AudioController.self) private var c
    @Binding var cursor: Int
    @Binding var browsing: Bool
    let fontScale: Double
    var fontFamily: ReadingFont = .system
    let onExit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            BackgroundBlooms(dimmed: true)
            Button(action: jump) {
                ReadingPanel(immersive: true, fontScale: fontScale,
                             fontFamily: fontFamily, highlightIndex: cursor)
            }
            .buttonStyle(ReadingPanelStyle(immersive: true, hint: { AnyView(EmptyView()) }))
            .focusEffectDisabled()
            .focused($focused)
            .onMoveCommand { dir in
                switch dir {
                case .up:    browsing = true; cursor = max(0, cursor - 1)
                case .down:  browsing = true; cursor = min(c.lines.count - 1, cursor + 1)
                case .left, .right: onExit()
                default: break
                }
            }
            // Click-and-hold the focused line toggles a bookmark on it. Select (short press) still
            // jumps playback to the line; the bookmarked-line box highlight is the confirmation.
            // `highPriorityGesture(LongPressGesture)` is the reliable tvOS idiom — a short Select
            // doesn't satisfy the long press, so it still reaches the button's `jump` action.
            .highPriorityGesture(LongPressGesture(minimumDuration: 0.4)
                .onEnded { _ in c.toggleBookmarkAtLine(cursor) })
            .onPlayPauseCommand { c.toggle() }
            .padding(.horizontal, 120).padding(.top, 24).padding(.bottom, 40)
            .overlay(alignment: .top) { hint }
        }
        .environment(\.colorScheme, .dark)
        .onExitCommand(perform: onExit)              // Back button exits (issue #2)
        .onChange(of: c.activeIndex) { _, i in if !browsing { cursor = i } }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    private var hint: some View {
        HStack(spacing: 22) {
            Label("Scroll", systemImage: "arrow.up.arrow.down")
            Label("Jump to line", systemImage: "play.circle")
            Label("Hold: bookmark", systemImage: "bookmark")
            Label("Back to exit", systemImage: "arrow.left")
        }
        .font(.system(size: 20, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 22).padding(.vertical, 11)
        .glassEffect(.regular, in: .capsule)
        .padding(.top, 10)
    }

    private func jump() {
        guard c.lines.indices.contains(cursor) else { return }
        c.seek(to: c.lines[cursor].start)
        c.play()
        browsing = false
    }
}

// MARK: - Reading panel button style (no system focus card)

/// A fully custom ButtonStyle for the reading panels: it renders ONLY the label, with no
/// scale, no background, and no system "focus card". Focus is shown with our own accent
/// border (normal reader) and the active-line caret. Using a custom style (rather than
/// `.plain`) is what suppresses the bright tvOS focus card and gives single-press Select.
private struct ReadingPanelStyle: ButtonStyle {
    var immersive = false
    let hint: () -> AnyView

    func makeBody(configuration: Configuration) -> some View {
        Content(immersive: immersive, label: configuration.label, hint: hint)
    }

    private struct Content<Label: View>: View {
        @Environment(\.isFocused) private var focused
        let immersive: Bool
        let label: Label
        let hint: () -> AnyView

        var body: some View {
            label
                // Normal reader: draw our own accent border + hint when focused. Focus mode
                // intentionally shows neither (the active-line caret marks position).
                .overlay {
                    if focused && !immersive {
                        RoundedRectangle(cornerRadius: 36).strokeBorder(Brand.accent, lineWidth: 4)
                    }
                }
                .overlay(alignment: .top) { if focused && !immersive { hint() } }
        }
    }
}

// MARK: - Cover column (metadata, chapters, bookmarks entry)

private struct CoverColumn: View {
    @Environment(AudioController.self) private var c
    let book: Book
    let compact: Bool
    @FocusState.Binding var focus: ReaderControl?
    @State private var showChapterList = false

    private var coverWidth: CGFloat { compact ? 214 : 270 }
    private var columnWidth: CGFloat { compact ? 252 : 310 }
    private var titleSize: CGFloat { compact ? 28 : 34 }
    private var authorSize: CGFloat { compact ? 19 : 22 }
    private var metaSize: CGFloat { compact ? 16 : 18 }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 14 : 18) {
            // Title shows below (see Text(book.title)); suppress the on-cover overlay so it
            // isn't duplicated on generated covers (issue #7). The Readalong wordmark sits
            // above the cover rather than printed on it (issue #4).
            VStack(alignment: .leading, spacing: compact ? 6 : 8) {
                // Prominent wordmark topping the reading-screen artwork (issue #4).
                ReadalongTag(size: compact ? 22 : 26)
                CoverView(book: book, width: coverWidth, showTitleOverlay: false)
            }
            VStack(alignment: .leading, spacing: compact ? 4 : 6) {
                Text(book.title).font(.system(size: titleSize, weight: .bold))
                    .foregroundStyle(.primary).lineLimit(2)
                    .minimumScaleFactor(0.82)
                Text(book.author).font(.system(size: authorSize)).foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(book.model).font(.system(size: metaSize, weight: .medium))
                    .foregroundStyle(.secondary).lineLimit(1).padding(.top, compact ? 4 : 6)
                Text(book.voice).font(.system(size: metaSize))
                    .foregroundStyle(.tertiary).lineLimit(1)
                if book.hasChapters { chapterNav.padding(.top, compact ? 8 : 12) }
            }
        }
        .frame(width: columnWidth, alignment: .leading)
        .sheet(isPresented: $showChapterList) { ChapterListView() }
    }

    // Prev/next chevrons flank a glass capsule that names the current chapter (no icon —
    // just the text, matching the transport pills). The chevrons are part of the reader's
    // focus chain so they reliably take focus and fire from chapter 1 onward.
    private var chapterNav: some View {
        HStack(spacing: compact ? 10 : 14) {
            // `enabled:` grays the chevron at the ends (IconGlassButton dims like CircleButton now).
            IconGlassButton(system: "chevron.left", enabled: c.hasPrevChapter) { c.prevChapter() }
                .focused($focus, equals: .prevChapter)
            // The chapter pill is now focusable: Select OR press-and-hold opens the full
            // all-chapters list. (A non-focusable view can't receive Siri Remote input on tvOS,
            // so the pill itself must be focusable for the long-press to fire.)
            ChapterPill(title: c.chapterTitle, compact: compact) { showChapterList = true }
                .focused($focus, equals: .chapter)
                .frame(maxWidth: compact ? 150 : 196)
            IconGlassButton(system: "chevron.right", enabled: c.hasNextChapter) { c.nextChapter() }
                .focused($focus, equals: .nextChapter)
        }
    }
}

/// Glass capsule naming the current chapter — same glass-pill look as the transport's
/// Focus/speed buttons, text only (no icon). Now focusable: Select OR press-and-hold opens
/// the all-chapters list (`onOpen`). A custom ButtonStyle keeps single-press Select and our
/// own accent focus ring (no bright system focus card), matching the reader's other buttons.
private struct ChapterPill: View {
    let title: String
    let compact: Bool
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) { Color.clear }
            .buttonStyle(ChapterPillStyle(title: title, compact: compact))
            // Siri Remote click-and-hold also opens the list (in addition to a normal Select).
            // `highPriorityGesture(LongPressGesture)` so the short Select still reaches the button.
            .highPriorityGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in onOpen() })
            .accessibilityLabel("Chapter: \(title)")
            .accessibilityHint("Opens the chapter list")
    }
}

private struct ChapterPillStyle: ButtonStyle {
    let title: String
    let compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        Content(title: title, compact: compact, pressed: configuration.isPressed)
    }
    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let title: String
        let compact: Bool
        let pressed: Bool
        var body: some View {
            Text(title)
                .font(.system(size: compact ? 18 : 20, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.horizontal, compact ? 18 : 22)
                .frame(height: compact ? 56 : 64)
                .frame(maxWidth: .infinity)
                .background(scheme.controlFill, in: .capsule)
                .overlay(Capsule().strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
                .scaleEffect(pressed ? 1.04 : (focused ? 1.1 : 1))
                .shadow(color: .black.opacity(focused ? 0.4 : 0), radius: focused ? 20 : 0, y: 6)
                .animation(Layout.focusSpring, value: focused)
                .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}

// MARK: - Reading panel

private struct ReadingPanel: View {
    @Environment(AudioController.self) private var c
    @Environment(\.colorScheme) private var scheme
    let immersive: Bool
    let fontScale: Double
    var fontFamily: ReadingFont = .system
    let highlightIndex: Int

    var body: some View {
        let marked = c.bookmarkedLineIndices
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: (immersive ? 36 : 30) * fontScale) {
                    ForEach(c.lines) { seg in
                        LyricLine(text: seg.text,
                                  active: seg.index == highlightIndex,
                                  near: abs(seg.index - highlightIndex) == 1,
                                  bookmarked: marked.contains(seg.index),
                                  immersive: immersive, fontScale: fontScale,
                                  fontFamily: fontFamily)
                            .id(seg.index)
                    }
                }
                .padding(.vertical, 200)
                .padding(.horizontal, immersive ? 40 : 46)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollClipDisabled()
            .mask(LinearGradient(stops: [
                .init(color: .clear, location: 0.0),
                .init(color: .black, location: 0.20),
                .init(color: .black, location: 0.80),
                .init(color: .clear, location: 1.0),
            ], startPoint: .top, endPoint: .bottom))
            .onChange(of: highlightIndex) { _, i in
                withAnimation(.easeInOut(duration: 0.45)) { proxy.scrollTo(max(0, i), anchor: .center) }
            }
            .onAppear { proxy.scrollTo(max(0, highlightIndex), anchor: .center) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(immersive ? Color.clear : scheme.panelFill)
        .clipShape(.rect(cornerRadius: 36))
        .overlay(immersive ? nil : RoundedRectangle(cornerRadius: 36)
            .strokeBorder(scheme.hairline, lineWidth: 1))
    }
}

private struct LyricLine: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    let active: Bool
    let near: Bool
    var bookmarked: Bool = false
    let immersive: Bool
    let fontScale: Double
    var fontFamily: ReadingFont = .system

    // Constant size for ALL lines so the active line never shifts the layout.
    private var size: CGFloat { (immersive ? 50 : 44) * fontScale }
    private var style: AnyShapeStyle {
        active ? AnyShapeStyle(.primary) : (near ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
    }

    var body: some View {
        Text(text)
            // Same size/weight/lineSpacing across faces so switching never reflows the layout.
            .font(readingFont(fontFamily, size: size, weight: .semibold))   // constant weight → no reflow
            .foregroundStyle(style)
            .lineSpacing(7)
            .padding(.leading, 26)
            // Translucent box around a bookmarked passage. Drawn as an inflated background so it
            // never changes the line's layout, and scheme-aware so it reads on light AND dark.
            .background {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Brand.accent2.opacity(scheme.isDark ? 0.16 : 0.30))
                    .overlay(RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Brand.accent2.opacity(scheme.isDark ? 0.55 : 0.85), lineWidth: 2))
                    .padding(EdgeInsets(top: -7, leading: 14, bottom: -7, trailing: -14))
                    .opacity(bookmarked ? 1 : 0)
                    .animation(.easeInOut(duration: 0.25), value: bookmarked)
            }
            .overlay(alignment: .leading) {
                Capsule().fill(Brand.accent).frame(width: 7).padding(.vertical, 4)
                    .opacity(active ? 1 : 0)
            }
            .shadow(color: active ? Brand.accent.opacity(0.35) : .clear, radius: 22)
            .animation(.easeInOut(duration: 0.25), value: active)
            .animation(.easeInOut(duration: 0.25), value: near)
    }
}
