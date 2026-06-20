import SwiftUI

struct LibraryView: View {
    @Environment(AudioController.self) private var c
    @Environment(LibraryStore.self) private var store
    /// Open a book in the reader. `resumeAt` (when non-nil) jumps to an explicit chapter+time
    /// without overwriting the book's saved resume point — used by the bookmarks sheet.
    let open: (Book, _ resumeAt: (chapter: Int, time: Double)?) -> Void
    @State private var showImport = false
    /// Non-nil while the "Change Artwork" sheet is presented for a specific book (issue #5).
    @State private var artworkBook: Book?
    /// Non-nil while the per-book "Bookmarks" sheet is presented (press-and-hold a card).
    @State private var bookmarksBook: Book?
    /// Bumped on `CoverStore.didChange` to force the cards to re-read overrides and redraw. Another
    /// agent owns the custom-artwork path; this grid must pick up a cover override the instant it
    /// lands, so we redraw on the notification (re-reading `CoverView` at render time is enough).
    @State private var coverRefresh = 0
    /// Bumped on sort/order/recency changes so the grid re-reads `store.sorted` and re-lays out.
    @State private var sortRefresh = 0

    /// The book currently "picked up" for rearranging (Apple-style edit mode). Non-nil ⇒ the grid
    /// is in rearrange mode: every book tile jiggles and the directional pad MOVES this tile within
    /// the custom order instead of changing focus. nil ⇒ normal browsing.
    @State private var rearrangingId: String?

    /// Drives the tvOS focus engine. We seed default focus on the Continue panel and group the
    /// header / continue / grid into `.focusSection()`s so DOWN flows header → continue → books.
    @FocusState private var focus: LibraryFocus?

    /// Non-nil while the press-and-hold "delete this book" confirmation popup is shown. Deletion itself
    /// requires a deliberate hold-to-confirm inside the popup (`DeleteBookConfirmView`), so a book is
    /// never removed by a stray press.
    @State private var deletingBook: Book?

    private var currentBook: Book {
        c.book ?? store.sorted.first ?? Catalog.bundled[0]
    }

    /// Every book, in the user's chosen sort order. The grid shows all of them, so "Move" reasons
    /// about the full list — nothing is hidden past a cap.
    ///
    /// `store.sorted` reads `LibrarySortStore`/`BookOrderStore`/`RecencyStore`, which are plain
    /// `UserDefaults` façades (not `@Observable`), so a sort/order/recency change wouldn't re-run
    /// `body` on its own. Touching `sortRefresh` here — which the notification observers bump —
    /// makes `body` depend on it, so the freshly-ordered list flows into the `ForEach` and tiles
    /// animate to their new slots without losing identity/focus.
    private var displayedBooks: [Book] {
        _ = sortRefresh
        return store.sorted
    }

    /// Record that a book was opened (drives the `.recent` sort) right before resuming it.
    /// `resumeAt` forwards an explicit bookmark target to `open` (which then lands there without
    /// clobbering the book's real saved progress); nil resumes the book's own saved spot.
    private func openTracking(_ book: Book, resumeAt: (chapter: Int, time: Double)? = nil) {
        RecencyStore.record(book.id)
        open(book, resumeAt)
    }

    /// Adapter for sub-views that take a plain `(Book) -> Void` open handler (Continue panel, cards):
    /// resume the book at its own saved spot.
    private func openBook(_ book: Book) { openTracking(book) }

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 28) {
                // Each focusable band is its own `.focusSection()` (Continue panel, and inside
                // `librarySection` the Sort row + the grid). tvOS routes UP/DOWN *between* sections
                // by proximity, so DOWN from the Sort control (top-right) reliably reaches the grid
                // instead of trapping focus. The header band has no focusable views, so it needs none.
                header
                ContinuePanel(book: currentBook, open: openBook)
                    .focusSection()
                    .focused($focus, equals: .continuePanel)
                librarySection
                Spacer(minLength: 0)
            }
            .padding(.horizontal, LibraryLayout.pageX)
            .padding(.top, LibraryLayout.pageTop)
            .padding(.bottom, LibraryLayout.pageBottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        // Land focus on the Resume panel when the library appears, so the very first DOWN press
        // already has somewhere obvious to go (and UP returns to it from the books).
        .defaultFocus($focus, .continuePanel)
        // NB: we deliberately do NOT key the whole view on a refresh token. `sortRefresh` re-runs
        // `body` (it's read in `displayedBooks`), so the reordered `store.sorted` flows into the
        // `ForEach` and SwiftUI MOVES the existing tiles to their new slots — same identities, so
        // focus and the picked-up state survive a live drag. `coverRefresh` is applied as `.id` on
        // the grid alone (see `librarySection`) to force a hard cover re-read; cover changes never
        // happen mid-drag, so that subtree reset is harmless and keeps `rearrangingId` intact.
        .sheet(isPresented: $showImport) { ImportView() }
        .sheet(item: $artworkBook) { CoverPickerView(book: $0) }
        .sheet(item: $bookmarksBook) { book in
            LibraryBookmarksView(book: book) { mark in
                // Jump straight to the bookmark via the explicit resume target — this lands the
                // reader at the saved spot WITHOUT overwriting the book's real progress.
                openTracking(book, resumeAt: (chapter: mark.chapter, time: mark.time))
            }
        }
        // Press-and-hold a book → "Remove from Library" opens this popup, where the delete itself
        // requires a deliberate hold-to-confirm (so a stray press can never remove a book).
        .sheet(item: $deletingBook) { book in
            DeleteBookConfirmView(book: book) {
                store.removeImported(book)
                deletingBook = nil
            }
        }
        .onAppear { if launchArg("present") == "import" { showImport = true } }
        .onReceive(NotificationCenter.default.publisher(for: CoverStore.didChange)) { _ in
            coverRefresh += 1
        }
        // Re-sort live when the mode flips (incl. a reorder switching us to .custom) or a book
        // is opened (recency) or moved (custom order).
        .onReceive(NotificationCenter.default.publisher(for: LibrarySortStore.didChange)) { _ in sortRefresh += 1 }
        .onReceive(NotificationCenter.default.publisher(for: BookOrderStore.didChange)) { _ in sortRefresh += 1 }
        .onReceive(NotificationCenter.default.publisher(for: RecencyStore.didChange)) { _ in sortRefresh += 1 }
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
        let books = displayedBooks
        // "Move" reasons about the full displayed order (no cap), so the book lands exactly where
        // the user sees it.
        let visibleIds = books.map(\.id)
        return VStack(alignment: .leading, spacing: 22) {
            // The "Your Library" title + Sort control are their own focus section, separate from the
            // grid below. Delimiting them lets the engine treat DOWN from Sort as a move into the
            // next section (the books) rather than a search for a neighbour in the same region.
            HStack(alignment: .center, spacing: 18) {
                Text("Your Library")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                // A live hint replaces the Sort control while rearranging so the interaction is
                // discoverable on a remote (there's no on-screen affordance otherwise).
                if rearrangingId != nil {
                    RearrangeHint()
                } else {
                    SortControl()
                }
            }
            .focusSection()

            // 7-ACROSS grid: a vertical `LazyVGrid` of 7 fixed columns. The Add-a-Book tile is the
            // first cell, then every book fills left→right and wraps DOWN to the next row — the
            // standard library/App-Store grid ("stacks like a library"). Vertical scroll handles
            // overflow rows. The whole grid is one focus section so DOWN from the header/Sort lands
            // here regardless of horizontal position; within it the engine routes by tile geometry
            // (LEFT/RIGHT within a row, UP/DOWN between rows).
            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(columns: LibraryLayout.gridColumns,
                          alignment: .leading,
                          spacing: LibraryLayout.rowSpacing) {
                    AddBookTile { showImport = true }
                    ForEach(books) { book in
                        BookTile(book: book,
                                 open: openBook,
                                 changeArtwork: { artworkBook = $0 },
                                 showBookmarks: { bookmarksBook = $0 },
                                 visibleIds: visibleIds,
                                 rearrangingId: $rearrangingId,
                                 confirmDelete: { deletingBook = $0 })
                    }
                }
                // Room around the focused tile's grow/glow + the picked-up lift so neither clips.
                .padding(.vertical, 16)
                .padding(.horizontal, 6)
            }
            // Hard-reset the grid subtree on a cover override so every `CoverView` re-reads
            // `CoverStore` (a value-equal tile may otherwise skip its `body`). This is scoped to the
            // grid — below `rearrangingId`'s state — and cover edits never happen mid-drag, so the
            // reset never disturbs an in-progress rearrange.
            .id(coverRefresh)
            .focusSection()
            // Back/Menu drops a picked-up tile and exits rearrange mode, committing the order. When
            // not rearranging this is a no-op so Back keeps its normal (leave-tab) behaviour.
            .onExitCommand { if rearrangingId != nil { rearrangingId = nil } }
            // Leaving the Library tab (e.g. to Reading) tears this view down. If a tile were still
            // picked up, its `repeatForever` jiggle would otherwise keep running and the tiles would
            // visibly "jump"/snap as focus is yanked during the tab transition. Clear the rearrange
            // state WITHOUT animation so the shelf is at rest the instant we leave — no oscillation or
            // scale change rides across the switch. (Re-entering the tab starts fresh in normal mode.)
            .onDisappear {
                if rearrangingId != nil {
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) { rearrangingId = nil }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Focus

/// Focus targets on the library page. Only the Continue panel needs an explicit anchor — it's the
/// default landing spot and the natural "home" the focus engine returns to from the grid.
private enum LibraryFocus: Hashable {
    case continuePanel
}

// MARK: - Sort control

/// Focusable sort picker in the library header. A glass `Menu` fits the tvOS focus model and the
/// app's glass aesthetic better than a segmented control. Writing `LibrarySortStore.current` posts
/// a change the library observes to re-sort live.
private struct SortControl: View {
    /// Local mirror of the persisted mode so the button label updates immediately on pick.
    @State private var mode = LibrarySortStore.current

    var body: some View {
        Menu {
            // .custom is offered too: picking it (or any reorder) honours the hand-arranged order.
            ForEach(LibrarySort.allCases) { sort in
                Button { choose(sort) } label: {
                    Label(sort.label, systemImage: mode == sort ? "checkmark" : sort.symbol)
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 20, weight: .semibold))
                // "Sort" localizes; the mode label is already a resolved (localized) string, shown
                // verbatim so it isn't looked up a second time.
                Text("Sort") + Text(verbatim: ": \(mode.label)")
            }
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 22).padding(.vertical, 12)
            .glassEffect(.regular, in: .capsule)
        }
        .menuStyle(.button)
        .accessibilityLabel("\(String(localized: "Sort library, currently")) \(mode.label)")
        .onReceive(NotificationCenter.default.publisher(for: LibrarySortStore.didChange)) { _ in
            mode = LibrarySortStore.current      // keep the label in sync when a reorder flips us to .custom
        }
    }

    private func choose(_ sort: LibrarySort) {
        LibrarySortStore.current = sort
        mode = sort
    }
}

/// On-screen hint shown in place of the Sort control while a tile is picked up, so the
/// move-with-arrows / Select-to-drop interaction is discoverable on a remote.
private struct RearrangeHint: View {
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                .font(.system(size: 20, weight: .semibold))
            Text("Move with the arrows · Select to drop")
                .font(.system(size: 22, weight: .semibold))
        }
        .foregroundStyle(Brand.accent)
        .padding(.horizontal, 22).padding(.vertical, 12)
        .glassEffect(.regular, in: .capsule)
        .accessibilityLabel("Rearranging. Move with the arrows, Select to drop.")
    }
}

// MARK: - Grid layout

private enum LibraryLayout {
    static let pageX: CGFloat = 120
    static let pageTop: CGFloat = 84
    static let pageBottom: CGFloat = 48

    /// Seven across — the user's exact correction ("seven books horizontal"). On a 1920-wide tvOS
    /// screen, usable width ≈ 1920 − 2×pageX = 1680; with 6 inter-column gaps of `columnSpacing`
    /// that leaves ≈ 1512 for 7 tiles → ≈ 216pt each. We size the cover a touch narrower (196) so
    /// the tile's title/author have side air and the focus grow/glow never collides with a
    /// neighbour. `.fixed` (not `.flexible`) keeps the 7 columns deterministic and identically wide.
    static let columns = 7
    static let coverWidth: CGFloat = 196
    static let columnSpacing: CGFloat = 28
    static let rowSpacing: CGFloat = 34

    static let gridColumns: [GridItem] =
        Array(repeating: GridItem(.fixed(coverWidth), spacing: columnSpacing, alignment: .top),
              count: columns)
}

// MARK: - Continue panel

private struct ContinuePanel: View {
    let book: Book
    let open: (Book) -> Void
    @Environment(AudioController.self) private var c

    var body: some View {
        // Slim hero band so the 7-across grid has vertical room: small cover, title/author, an
        // inline progress bar, and the Resume pill — laid out in one compact row, not a tall stack.
        Button { open(book) } label: {
            HStack(spacing: 24) {
                CoverView(book: book, width: 96, corner: 16, flat: true)
                VStack(alignment: .leading, spacing: 8) {
                    Text(book.title)
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(book.author)
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                    progressRow
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Label("Resume", systemImage: "play.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Brand.onAccent)
                    .padding(.horizontal, 24)
                    .frame(height: 52)
                    .background(Brand.accent, in: .capsule)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, minHeight: 140, maxHeight: 140, alignment: .leading)
            .background(panelBackground)
            .clipShape(.rect(cornerRadius: 26))
            .overlay(
                RoundedRectangle(cornerRadius: 26)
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

// MARK: - Add-a-Book tile

/// Cover-shaped "Add a Book" tile that leads the grid (the very first cell, position 1). Same
/// footprint as a `BookTile` cover so the row reads as an even shelf; a dashed plus keeps it
/// visually distinct as the upload entry point. It is pinned at position 1 and never jiggles or
/// moves — books rearrange around it.
private struct AddBookTile: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(AddBookTileStyle())
            .accessibilityLabel("Add a book")
    }

    private struct AddBookTileStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            Content(pressed: configuration.isPressed)
        }

        private struct Content: View {
            @Environment(\.colorScheme) private var scheme
            @Environment(\.isFocused) private var focused
            let pressed: Bool

            private var height: CGFloat { LibraryLayout.coverWidth * 1.42 }

            var body: some View {
                VStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 18)
                            .fill(scheme.controlFill)
                        RoundedRectangle(cornerRadius: 18)
                            .strokeBorder(
                                focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary.opacity(0.7)),
                                style: StrokeStyle(lineWidth: focused ? 4 : 2.5, dash: [10, 8]))
                        VStack(spacing: 10) {
                            Image(systemName: "plus")
                                .font(.system(size: 46, weight: .semibold))
                            Text("Add a Book")
                                .font(.system(size: 22, weight: .semibold))
                        }
                        .foregroundStyle(focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                    }
                    .frame(width: LibraryLayout.coverWidth, height: height)
                    .scaleEffect(focused ? 1.06 : (pressed ? 0.98 : 1))
                    .shadow(color: Brand.accent.opacity(focused ? 0.30 : 0), radius: 22, y: 10)

                    // Subtitle beneath, mirroring a book tile's title/author block so the row aligns.
                    VStack(spacing: 2) {
                        Text("Upload over Wi-Fi")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                            .lineLimit(1)
                        Text(" ")
                            .font(.system(size: 16, weight: .medium))
                    }
                    .frame(width: LibraryLayout.coverWidth)
                }
                .animation(Layout.focusSpring, value: focused)
                .animation(.easeOut(duration: 0.12), value: pressed)
            }
        }
    }
}

// MARK: - Book tile

/// Cover-forward library card: the cover is the point, with title + author beneath. No READALONG
/// tag (user req) — `ReadalongTag` stays in Components.swift for the reader only. Seven of these
/// (plus the Add tile) fill a row; rows wrap DOWN. Press-and-hold a tile to pick it up for
/// Apple-style rearranging; the directional pad then moves it within the custom order.
private struct BookTile: View {
    @Environment(LibraryStore.self) private var store
    let book: Book
    let open: (Book) -> Void
    /// Present the artwork picker for this book (issue #5). Available for ALL books.
    let changeArtwork: (Book) -> Void
    /// Present this book's bookmarks sheet (shown only when it has bookmarks).
    let showBookmarks: (Book) -> Void
    /// The displayed order's ids — the basis for "Move" (reorder relative to what's on screen).
    let visibleIds: [String]
    /// The id of the book currently picked up for rearranging (binding into the parent). When this
    /// equals `book.id` the tile is the one being moved; when non-nil at all every tile jiggles.
    @Binding var rearrangingId: String?
    /// Ask the parent to show the hold-to-confirm delete popup for this book (from the context menu).
    let confirmDelete: (Book) -> Void

    private var index: Int? { visibleIds.firstIndex(of: book.id) }
    private var bookmarks: [BookmarkStore.Bookmark] { BookmarkStore.list(for: book.id) }
    private var isRearranging: Bool { rearrangingId != nil }
    private var isPickedUp: Bool { rearrangingId == book.id }

    var body: some View {
        Button { handlePrimaryAction() } label: { Color.clear }
            .buttonStyle(BookTileStyle(book: book,
                                       jiggling: isRearranging,
                                       pickedUp: isPickedUp,
                                       // Vary the jiggle phase per tile (by grid position) so the
                                       // shelf wobbles organically rather than in lockstep.
                                       phase: Double((index ?? 0) % 4) * 0.05))
            // FOCUS LOCK for rearrange — done WITHOUT touching normal-mode focus. While a tile is
            // picked up, every OTHER tile is made non-focusable (`.focusSuppressed`), so the focus
            // engine has nowhere to send focus but the picked-up tile: each directional press falls
            // through to `onMoveCommand` (a single-press move) and Select can only ever land on the
            // picked-up tile (so it drops). CRUCIAL: in NORMAL mode no focus modifier is applied at all.
            // The previous version applied `.focusable()`/`.focused()` to the Button always, which stole
            // focus from the Button and broke its `@Environment(\.isFocused)` highlight AND its Select
            // action — the "no highlight on the cursor / can't drop with Select" regression. Suppressing
            // only the *other* tiles, only *during* rearrange, keeps the Button's natural focus intact.
            .focusSuppressed(isRearranging && !isPickedUp)
            // While THIS tile is picked up, the directional pad MOVES it within the order instead of
            // changing focus: left/right swap with the adjacent tile, up/down move a full row (±7 in a
            // 7-wide grid). Focus is locked to this tile by the suppression above, so every press reaches
            // here — one press, one move. The tile keeps its identity through the reorder, so focus
            // follows it to its new slot automatically (no manual re-pin needed).
            .onMoveCommand { dir in
                guard isPickedUp else { return }
                switch dir {
                case .left:  move(by: -1)
                case .right: move(by: +1)
                case .up:    move(by: -LibraryLayout.columns)
                case .down:  move(by: +LibraryLayout.columns)
                @unknown default: break
                }
            }
            // Play/Pause also drops the tile (mirrors Select) so either remote button commits.
            .onPlayPauseCommand { if isPickedUp { drop() } }
            // Press-and-hold (the tvOS context menu) is the entry point for Rearrange and Delete, plus
            // artwork / bookmarks / discrete moves. The old long-press-to-pick-up gesture was REMOVED so
            // this menu is reliably reachable on a hold — that gesture used to swallow the hold, which is
            // why "delete on press-and-hold" never appeared. Rearrange now starts from the menu item.
            .contextMenu {
                Button { changeArtwork(book) } label: {
                    Label("Change Artwork…", systemImage: "paintpalette")
                }
                if !bookmarks.isEmpty {
                    Button { showBookmarks(book) } label: {
                        Label("Bookmarks (\(bookmarks.count))", systemImage: "bookmark")
                    }
                }
                Button { pickUp() } label: {
                    Label("Rearrange", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                }
                // Discrete moves remain for users who prefer them to the live drag.
                if let i = index {
                    if i > 0 {
                        Button { moveOneToward(.front) } label: { Label("Move Left", systemImage: "arrow.left") }
                        Button { moveToFront() } label: { Label("Move to Front", systemImage: "arrow.up.to.line") }
                    }
                    if i < visibleIds.count - 1 {
                        Button { moveOneToward(.back) } label: { Label("Move Right", systemImage: "arrow.right") }
                    }
                }
                if book.isImported {
                    Button(role: .destructive) { confirmDelete(book) } label: {
                        Label("Remove from Library", systemImage: "trash")
                    }
                }
            }
    }

    // MARK: actions

    /// Short Select. Exactly two outcomes, and crucially NEVER both:
    ///   • this tile is the picked-up one ⇒ DROP it (commit the order) and return — it does not also
    ///     open the book; the early branch means `open(book)` is never reached on a drop.
    ///   • normal browsing ⇒ open the book.
    /// While some *other* tile is picked up this tile isn't focusable, so Select can't land here at
    /// all — Select can only ever reach the picked-up tile (where it drops) or a tile in normal mode.
    private func handlePrimaryAction() {
        if isPickedUp { drop(); return }
        open(book)
    }

    /// Enter rearrange mode with this tile lifted (from the context menu "Rearrange"). Switching to
    /// .custom first makes the manual order authoritative; the grid re-reads `store.sorted` off the
    /// resulting store change. Focus is already on this tile (the menu opened from it), and the
    /// `.focusSuppressed` lock keeps it here as the other tiles drop out of the focus pool.
    private func pickUp() {
        guard rearrangingId == nil else { return }
        LibrarySortStore.current = .custom
        withAnimation(.easeOut(duration: 0.18)) { rearrangingId = book.id }
    }

    /// Drop the picked-up tile and leave rearrange mode, committing the current (persisted) order.
    /// This ONLY clears `rearrangingId`; it never opens the reader, so the user can drop a book in
    /// place and immediately pick up another and do several in a row. Focus stays on this tile, which
    /// becomes a normal focusable tile again as the others rejoin the focus pool.
    private func drop() {
        withAnimation(.easeOut(duration: 0.18)) { rearrangingId = nil }
    }

    /// Move the picked-up tile `delta` positions within the visible order (clamped so it can't pass
    /// position 0 — books rearrange *around* the pinned Add tile). Implemented as a walk of single
    /// adjacent swaps via `BookOrderStore.moveLeft`/`moveRight` (the only public mutators — this
    /// file may not edit the store): each step swaps the tile past one neighbour, so an up/down move
    /// slides it the full ±7 while shifting the passed items by one. Threading the evolving order
    /// into `within:` makes the store persist the final arrangement; the grid re-reads it live, and
    /// focus follows because the tile keeps its identity and stays the picked-up one.
    private func move(by delta: Int) {
        guard let from = index else { return }
        let target = max(0, min(visibleIds.count - 1, from + delta))
        guard target != from else { return }
        var ids = visibleIds
        var pos = from
        let step = target > from ? 1 : -1
        while pos != target {
            if step > 0 { BookOrderStore.moveRight(book.id, within: ids) }
            else        { BookOrderStore.moveLeft(book.id, within: ids) }
            ids.swapAt(pos, pos + step)   // mirror the store's swap so the next step's `within:` is current
            pos += step
        }
    }

    // Discrete context-menu moves: switch to .custom, then mutate the order via the store.
    private enum Direction { case front, back }
    private func moveOneToward(_ d: Direction) {
        LibrarySortStore.current = .custom
        switch d {
        case .front: BookOrderStore.moveLeft(book.id, within: visibleIds)
        case .back:  BookOrderStore.moveRight(book.id, within: visibleIds)
        }
    }
    private func moveToFront() {
        LibrarySortStore.current = .custom
        BookOrderStore.moveToFront(book.id, within: visibleIds)
    }
}

private struct BookTileStyle: ButtonStyle {
    let book: Book
    let jiggling: Bool
    let pickedUp: Bool
    let phase: Double

    func makeBody(configuration: Configuration) -> some View {
        Content(book: book, jiggling: jiggling, pickedUp: pickedUp, phase: phase,
                pressed: configuration.isPressed)
    }

    private struct Content: View {
        let book: Book
        let jiggling: Bool
        let pickedUp: Bool
        let phase: Double
        let pressed: Bool
        @Environment(\.isFocused) private var focused

        private var height: CGFloat { LibraryLayout.coverWidth * 1.42 }

        var body: some View {
            VStack(spacing: 12) {
                CoverView(book: book, width: LibraryLayout.coverWidth, corner: 18, flat: true)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .strokeBorder(Brand.accent.opacity(borderOpacity), lineWidth: pickedUp ? 4 : 3))
                    .frame(width: LibraryLayout.coverWidth, height: height)

                VStack(spacing: 2) {
                    Text(book.title)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                        .lineLimit(1)
                    Text(book.author)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(width: LibraryLayout.coverWidth)
            }
            // Picked-up tile lifts + scales + shadows the most; a merely-focused tile grows a
            // little; the picked tile keeps a lift even though it owns the pad (no focus ring move).
            .scaleEffect(scale)
            .shadow(color: book.accent.opacity(shadowOpacity), radius: pickedUp ? 30 : 20, y: pickedUp ? 16 : 8)
            // Apple-style jiggle: a gentle, slow continuous rotation oscillation while in rearrange
            // mode, lightly phase-shifted per tile so the shelf wobbles organically (not in lockstep).
            // Tuned to be a subtle wobble rather than a fast vibrate.
            .rotationEffect(.degrees(jiggling ? 1.0 : 0))
            .animation(jiggleAnimation, value: jiggling)
            .animation(Layout.focusSpring, value: focused)
            .animation(.easeOut(duration: 0.12), value: pressed)
            .animation(.easeOut(duration: 0.18), value: pickedUp)
        }

        private var scale: CGFloat {
            if pickedUp { return 1.14 }
            if focused { return 1.08 }
            return pressed ? 0.98 : 1
        }
        private var borderOpacity: Double { pickedUp ? 1 : (focused ? 1 : 0) }
        private var shadowOpacity: Double { pickedUp ? 0.55 : (focused ? 0.30 : 0) }

        /// Continuous ±1.0° wiggle at ~0.5s per half-cycle while rearranging — a calm, slow wobble;
        /// a normal spring when it stops (so it settles upright). The small `.delay(phase)` lightly
        /// desynchronises tiles for an organic look without making the shelf look busy.
        private var jiggleAnimation: Animation {
            jiggling
                ? .easeInOut(duration: 0.5).repeatForever(autoreverses: true).delay(phase)
                : Layout.focusSpring
        }
    }
}

// MARK: - Focus suppression helper

private extension View {
    /// Make a view non-focusable ONLY when `suppressed`, leaving its natural focusability otherwise.
    /// Used to lock focus onto the picked-up tile during rearrange WITHOUT ever applying `.focusable()`
    /// to a `Button` in normal mode — doing that steals focus from the Button and breaks both its
    /// `@Environment(\.isFocused)` highlight and its Select action (the regression this fixes).
    @ViewBuilder func focusSuppressed(_ suppressed: Bool) -> some View {
        if suppressed { self.focusable(false) } else { self }
    }
}

// MARK: - Delete confirmation popup

/// The press-and-hold "remove this book" confirmation (Library). Removing an imported book deletes its
/// package + audio from this Apple TV and can't be undone, so it's gated behind a deliberate
/// hold-to-confirm — a single stray press can never delete a book. Back / Cancel dismisses without
/// deleting; completing the hold calls `onDelete` (the parent removes the book and closes the popup).
private struct DeleteBookConfirmView: View {
    @Environment(\.dismiss) private var dismiss
    let book: Book
    let onDelete: () -> Void

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 28) {
                SheetHeader(title: "Remove “\(book.title)”?",
                            subtitle: "This deletes the book and its audio from this Apple TV. You can't undo it.")

                HStack(spacing: 24) {
                    CoverView(book: book, width: 130, corner: 16, flat: true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(book.title).font(.system(size: 28, weight: .bold)).foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(book.author).font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }

                HoldToConfirmButton(title: "Hold to delete “\(book.title)”",
                                    systemImage: "trash", holdDuration: 1.6) {
                    onDelete()
                }

                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }
                        .buttonStyle(.bordered).tint(Brand.accent)
                        .font(.system(size: 24, weight: .semibold))
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, Layout.edgeH).padding(.top, 50).padding(.bottom, 40)
        }
        .onExitCommand { dismiss() }
    }
}
