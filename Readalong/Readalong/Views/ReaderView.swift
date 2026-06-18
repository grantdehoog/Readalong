import SwiftUI

struct ReaderView: View {
    @Environment(AudioController.self) private var c
    @Environment(ThemeManager.self) private var settings
    @Environment(\.colorScheme) private var scheme
    @State private var immersive = false
    @State private var readerDark = false   // drives focus-mode dark scheme, toggled without animation
    @State private var cursor = 0           // focused/browsed line
    @State private var browsing = false     // user moved the cursor away from playback
    @FocusState private var focus: ReaderControl?   // normal reader (text + transport)
    @FocusState private var immersiveFocused: Bool  // expanded focus mode

    private var highlightIndex: Int {
        if immersive { return cursor }
        return (focus == .text && browsing) ? cursor : c.activeIndex
    }

    var body: some View {
        ZStack {
            BackgroundBlooms(dimmed: immersive)
            if c.book != nil {
                if immersive {
                    immersiveReader.transition(.opacity)
                } else {
                    normalReader.transition(.opacity)
                }
            } else {
                ContentUnavailableView("Nothing playing", systemImage: "text.book.closed",
                                       description: Text("Choose a book from your Library."))
            }
        }
        // Focus mode is a dark reading environment. The scheme is toggled without animation
        // (see setImmersive) so the transition no longer flashes black→white.
        .environment(\.colorScheme, readerDark ? .dark : scheme)
        // In focus mode the ONLY exit is a left/right swipe — swallow Menu here so it can't
        // drop out of (or navigate away from) the immersive reader.
        .onExitCommand(perform: immersive ? { } : nil)
        .onChange(of: c.activeIndex) { _, i in
            if (immersive || focus == .text) && !browsing { cursor = i }
        }
        .onChange(of: focus) { _, f in
            if f == .text { cursor = max(0, c.activeIndex); browsing = false }
        }
        .onAppear {
            if launchArg("immersive") == "1" { readerDark = true; immersive = true; enterImmersive() }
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
                    .padding(.bottom, compact ? 18 : 28)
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
        Button(action: seekToCursor) {
            ReadingPanel(immersive: false, fontScale: settings.fontScale, highlightIndex: highlightIndex)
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
        }
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20).padding(.vertical, 9)
        .glassEffect(.regular, in: .capsule)
        .padding(.top, 8)
    }

    // MARK: focus mode (expanded line-cursor reader)

    // Expanded focus mode: a Button + custom style (no system focus card) so a single
    // Select jumps to the highlighted line and up/down scroll the lines. The ONLY way out
    // is a left/right swipe (Menu is intercepted at the body level so it can't exit).
    private var immersiveReader: some View {
        Button(action: seekToCursor) {
            ReadingPanel(immersive: true, fontScale: settings.fontScale, highlightIndex: cursor)
        }
        .buttonStyle(ReadingPanelStyle(immersive: true, hint: { AnyView(EmptyView()) }))
        .focusEffectDisabled()           // keep focus mode dark — no light focus card flashing in
        .focused($immersiveFocused)
        .onMoveCommand { dir in
            switch dir {
            case .up:    browsing = true; cursor = max(0, cursor - 1)
            case .down:  browsing = true; cursor = min(c.lines.count - 1, cursor + 1)
            case .left, .right: exitImmersive()
            default: break
            }
        }
        .onPlayPauseCommand { c.toggle() }
        .padding(.horizontal, 120).padding(.top, 24).padding(.bottom, 40)
        .overlay(alignment: .top) { immersiveHint }
    }

    private var immersiveHint: some View {
        HStack(spacing: 22) {
            Label("Scroll", systemImage: "arrow.up.arrow.down")
            Label("Jump to line", systemImage: "play.circle")
            Label("Exit", systemImage: "arrow.left.and.right")
        }
        .font(.system(size: 20, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 22).padding(.vertical, 11)
        .glassEffect(.regular, in: .capsule)
        .padding(.top, 10)
    }

    // MARK: actions

    private func enterFocusMode() { setImmersive(true) }
    private func exitImmersive()  { setImmersive(false) }

    /// Toggle the expanded focus mode. The dark color scheme is switched in a
    /// non-animated transaction so SwiftUI doesn't cross-fade it (the cause of the
    /// black→white flash); only the dim + content cross-fade are animated.
    private func setImmersive(_ on: Bool) {
        var instant = Transaction(); instant.disablesAnimations = true
        withTransaction(instant) { readerDark = on }
        withAnimation(.easeInOut(duration: 0.4)) { immersive = on }
        if on { enterImmersive() } else { focus = .expand }
    }

    private func enterImmersive() {
        if let cur = Int(launchArg("cursor") ?? "") {   // screenshot hook
            cursor = max(0, min(c.lines.count - 1, cur)); browsing = true
        } else {
            cursor = max(0, c.activeIndex); browsing = false
        }
        DispatchQueue.main.async { immersiveFocused = true }
    }

    private func seekToCursor() {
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

    private var coverWidth: CGFloat { compact ? 214 : 270 }
    private var columnWidth: CGFloat { compact ? 252 : 310 }
    private var titleSize: CGFloat { compact ? 28 : 34 }
    private var authorSize: CGFloat { compact ? 19 : 22 }
    private var metaSize: CGFloat { compact ? 16 : 18 }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 14 : 18) {
            // Title shows below (see Text(book.title)); suppress the on-cover overlay so it
            // isn't duplicated on generated covers (issue #7).
            CoverView(book: book, width: coverWidth, showTitleOverlay: false)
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
    }

    // Prev/next chevrons flank a glass capsule that names the current chapter (no icon —
    // just the text, matching the transport pills). The chevrons are part of the reader's
    // focus chain so they reliably take focus and fire from chapter 1 onward.
    private var chapterNav: some View {
        HStack(spacing: compact ? 10 : 14) {
            IconGlassButton(system: "chevron.left") { c.prevChapter() }
                .disabled(!c.hasPrevChapter)
                .focused($focus, equals: .prevChapter)
            ChapterPill(title: c.chapterTitle, compact: compact)
                .frame(maxWidth: compact ? 150 : 196)
            IconGlassButton(system: "chevron.right") { c.nextChapter() }
                .disabled(!c.hasNextChapter)
                .focused($focus, equals: .nextChapter)
        }
    }
}

/// Non-interactive glass capsule naming the current chapter — same glass-pill look as the
/// transport's Focus/speed buttons, but text only (no icon).
private struct ChapterPill: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let compact: Bool

    var body: some View {
        Text(title)
            .font(.system(size: compact ? 18 : 20, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .padding(.horizontal, compact ? 18 : 22)
            .frame(height: compact ? 56 : 64)
            .frame(maxWidth: .infinity)
            .background(scheme.controlFill, in: .capsule)
            .accessibilityLabel("Chapter: \(title)")
    }
}

// MARK: - Reading panel

private struct ReadingPanel: View {
    @Environment(AudioController.self) private var c
    @Environment(\.colorScheme) private var scheme
    let immersive: Bool
    let fontScale: Double
    let highlightIndex: Int

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: (immersive ? 36 : 30) * fontScale) {
                    ForEach(c.lines) { seg in
                        LyricLine(text: seg.text,
                                  active: seg.index == highlightIndex,
                                  near: abs(seg.index - highlightIndex) == 1,
                                  immersive: immersive, fontScale: fontScale)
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
    let text: String
    let active: Bool
    let near: Bool
    let immersive: Bool
    let fontScale: Double

    // Constant size for ALL lines so the active line never shifts the layout.
    private var size: CGFloat { (immersive ? 50 : 44) * fontScale }
    private var style: AnyShapeStyle {
        active ? AnyShapeStyle(.primary) : (near ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
    }

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: .semibold))   // constant weight → no reflow
            .foregroundStyle(style)
            .lineSpacing(7)
            .padding(.leading, 26)
            .overlay(alignment: .leading) {
                Capsule().fill(Brand.accent).frame(width: 7).padding(.vertical, 4)
                    .opacity(active ? 1 : 0)
            }
            .shadow(color: active ? Brand.accent.opacity(0.35) : .clear, radius: 22)
            .animation(.easeInOut(duration: 0.25), value: active)
            .animation(.easeInOut(duration: 0.25), value: near)
    }
}
