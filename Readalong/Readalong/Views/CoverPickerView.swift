import SwiftUI

/// "Change Artwork" sheet (roadmap small-feature #5): pick a curated art style for a book's
/// cover. Each swatch is a live `GeneratedCover` preview rendered with that palette, plus a
/// "Reset to default" card that clears the override. Selecting persists via `CoverStore`
/// (which posts `CoverStore.didChange`) and dismisses.
///
/// Presented as a full-screen `.sheet` keyed by the selected book, matching the app's other
/// sheets (Import / Legal / Backup): `BackgroundBlooms`, Back-to-dismiss, glass surfaces.
struct CoverPickerView: View {
    @Environment(\.dismiss) private var dismiss
    let book: Book

    /// The currently-applied palette override (drives the selected checkmark on a swatch). Read
    /// on appear and after a tap so the grid reflects the live choice.
    @State private var selectedId: String?
    /// True when a custom uploaded image is the active cover — then the custom-image swatch shows
    /// (and is selected) and the upload card also shows a checkmark. Refreshed alongside `selectedId`.
    @State private var hasCustomImage = false
    /// Bumped whenever the override changes so the custom-image swatch re-reads the file (a new
    /// upload writes a fresh path, so we must invalidate any cached image in the swatch).
    @State private var imageToken = 0
    /// Presents the Wi-Fi cover-upload sheet (issue #5).
    @State private var showUpload = false

    // 4-up grid of swatches; the uploaded image (if any) leads, then the reset card, then palettes.
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 28), count: 4)

    var body: some View {
        ZStack {
            BackgroundBlooms()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    // Upload-your-own card, above the curated styles.
                    UploadCoverCard(selected: hasCustomImage) { showUpload = true }
                        .frame(maxWidth: 760)
                    Text("Or pick a built-in style")
                        .font(.system(size: 24, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.top, 4)
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 28) {
                        // The uploaded image, if any, leads the grid so the user SEES it worked and
                        // can re-select it. Selected when it's the active override (image > palette).
                        if hasCustomImage {
                            CustomImageSwatch(book: book, refreshToken: imageToken, selected: true) {
                                reselectImage()
                            }
                        }
                        ResetSwatch(book: book, selected: selectedId == nil && !hasCustomImage) { reset() }
                        ForEach(CoverPalette.presets) { palette in
                            PaletteSwatch(book: book, palette: palette,
                                          selected: selectedId == palette.id) { choose(palette) }
                        }
                    }
                    .focusSection()      // one focus region so up/down move cleanly through the grid
                }
                .frame(maxWidth: 1500, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Layout.edgeH).padding(.top, 50).padding(.bottom, 70)
            }
        }
        .onExitCommand { dismiss() }
        .onAppear { refreshSelection() }
        .sheet(isPresented: $showUpload) { CoverUploadView(book: book) }
        // A successful upload posts CoverStore.didChange — update the checkmarks live (the sheet
        // may stay open after the image lands).
        .onReceive(NotificationCenter.default.publisher(for: CoverStore.didChange)) { _ in
            refreshSelection()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Change Artwork").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
            Text("Upload your own image or pick a style for “\(book.title)”")
                .font(.system(size: 26)).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func refreshSelection() {
        hasCustomImage = CoverStore.imageURL(for: book.id) != nil
        selectedId = CoverStore.override(for: book.id)?.id
        imageToken &+= 1      // a new upload changes the image path — force the swatch to reload
    }

    private func choose(_ palette: CoverPalette) {
        CoverStore.set(palette, for: book.id)      // also clears any custom image (palette wins)
        selectedId = palette.id
        dismiss()
    }

    /// Re-apply the already-uploaded image as the active cover (the custom-image swatch). The image
    /// is normally already on top, so this just guarantees precedence and confirms the choice.
    private func reselectImage() {
        CoverStore.reselectImage(for: book.id)
        hasCustomImage = true
        selectedId = nil
        dismiss()
    }

    private func reset() {
        CoverStore.clear(for: book.id)             // clears palette AND custom image
        selectedId = nil
        hasCustomImage = false
        dismiss()
    }
}

// MARK: - Upload-your-own card

/// Leading card in the picker that opens the Wi-Fi cover uploader. Mirrors `AddBookCard`'s
/// dashed glass look so "bring your own image" reads as a sibling of "add a book".
private struct UploadCoverCard: View {
    /// True when a custom image is the active cover (shows a checkmark + "Current cover").
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(Style(selected: selected))
            .accessibilityLabel("Upload a custom cover image over Wi-Fi\(selected ? ", currently used" : "")")
    }

    private struct Style: ButtonStyle {
        let selected: Bool
        func makeBody(configuration: Configuration) -> some View {
            Content(selected: selected, pressed: configuration.isPressed)
        }
        private struct Content: View {
            @Environment(\.isFocused) private var focused
            let selected: Bool
            let pressed: Bool
            var body: some View {
                HStack(spacing: 18) {
                    Image(systemName: "wifi")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Upload custom image over Wi-Fi")
                            .font(.system(size: 24, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                        Text(selected ? "Current cover — send a new one to replace it"
                                      : "Send a photo from your phone or computer")
                            .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 16)
                    Image(systemName: selected ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(selected ? AnyShapeStyle(Brand.accent2)
                                                  : (focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary)))
                }
                .padding(.horizontal, 26).padding(.vertical, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial, in: .rect(cornerRadius: 22))
                .overlay(RoundedRectangle(cornerRadius: 22)
                    .strokeBorder(focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary.opacity(0.5)),
                                  style: StrokeStyle(lineWidth: focused ? 4 : 2, dash: focused ? [] : [10, 8])))
                .scaleEffect(pressed ? 0.99 : 1)
                .shadow(color: Brand.accent.opacity(focused ? 0.28 : 0), radius: 18, y: 8)
                .animation(Layout.focusSpring, value: focused)
                .animation(.easeOut(duration: 0.12), value: pressed)
            }
        }
    }
}

// MARK: - Wi-Fi cover uploader

/// Sheet that runs `UploadServer` in cover mode for `book` and shows the address + QR so the
/// user can send one image from their phone. Reuses the import-screen upload UX patterns
/// (`QRImage.make`, address + status line, start-on-appear / stop-on-disappear).
private struct CoverUploadView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let book: Book
    @State private var server = UploadServer()
    /// Seed focus on the Close/Done button so it's always reachable — this screen is otherwise all
    /// non-focusable content (address text + QR), and without a focused control the user can get
    /// stuck with no way to press Done (bug #3). Menu/Back still dismiss via `.onExitCommand`.
    @FocusState private var closeFocused: Bool

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Upload Cover Art").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
                    Text("Send an image for “\(book.title)” over Wi-Fi")
                        .font(.system(size: 26)).foregroundStyle(.secondary).lineLimit(1)
                }

                HStack(alignment: .top, spacing: 56) {
                    VStack(alignment: .leading, spacing: 18) {
                        step("1", "On a phone or computer on the same Wi-Fi, open the address (or scan the code).")
                        step("2", "Pick a portrait image (PNG or JPG, up to 5 MB).")
                        step("3", "Upload — the new cover appears here automatically.")

                        if let url = server.urlString {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("OPEN ON YOUR DEVICE").font(.system(size: 18, weight: .bold)).tracking(1.5)
                                    .foregroundStyle(.secondary)
                                Text(url)
                                    .font(.system(size: 38, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Brand.accent)
                            }
                            .padding(.top, 8)
                        }

                        Label(server.status, systemImage: server.coverApplied ? "checkmark.circle.fill" : "wifi")
                            .font(.system(size: 22))
                            .foregroundStyle(server.coverApplied ? Brand.accent : .secondary)
                            .padding(.top, 4)
                    }
                    Spacer(minLength: 0)
                    if let url = server.urlString, let qr = QRImage.make(url) {
                        qr.resizable().frame(width: 320, height: 320)
                            .padding(22).background(.white).clipShape(.rect(cornerRadius: 26))
                            .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
                    }
                }

                Spacer()
                Button(server.coverApplied ? "Done" : "Close") { dismiss() }
                    .buttonStyle(.glassProminent).tint(Brand.accent)
                    .font(.system(size: 28, weight: .semibold))
                    .focused($closeFocused)
            }
            .padding(70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        // Menu/Back closes the scene; the on-screen button is the explicit, always-focusable exit.
        .onExitCommand { dismiss() }
        .onAppear {
            server.startCoverMode(for: book.id)
            closeFocused = true                       // land focus on Close so it can't be missed
        }
        .onDisappear { server.stop() }
        // The moment a cover is accepted, pull focus to the now-"Done" button so the success state
        // is front-and-center and one click finishes (it's fine to confirm success here per spec).
        .onChange(of: server.coverApplied) { _, applied in if applied { closeFocused = true } }
    }

    private func step(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Text(n).font(.system(size: 22, weight: .bold)).foregroundStyle(Brand.onAccent)
                .frame(width: 38, height: 38).background(Brand.accent, in: .circle)
            Text(text).font(.system(size: 23)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 620, alignment: .leading)
        }
    }
}

// MARK: - Custom-image swatch (the user's uploaded cover)

/// Shows the actual uploaded cover image as a selectable swatch (issue #5, bug #2), so the user
/// SEES the upload worked and can re-select it. Selected (checkmark) when the image is the active
/// override — which it is whenever one exists, since adopting an image clears any palette.
/// `refreshToken` is bumped by the picker after an upload so a NEW image (fresh on-disk path) is
/// reloaded rather than showing a stale cached one.
private struct CustomImageSwatch: View {
    let book: Book
    let refreshToken: Int
    let selected: Bool
    let action: () -> Void

    /// Load the image off the stored path. Re-evaluated when `refreshToken` changes (a new upload
    /// writes a different filename, so the previously-loaded UIImage must be discarded).
    private var image: UIImage? {
        _ = refreshToken
        guard let url = CoverStore.imageURL(for: book.id) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(SwatchStyle(book: book, palette: nil, customImage: image,
                                     name: "Your image", selected: selected))
            .accessibilityLabel("Your uploaded cover\(selected ? ", selected" : "")")
    }
}

// MARK: - Palette swatch (live generated-cover preview)

private struct PaletteSwatch: View {
    let book: Book
    let palette: CoverPalette
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(SwatchStyle(book: book, palette: palette, name: palette.name, selected: selected))
            .accessibilityLabel("\(palette.name) cover\(selected ? ", selected" : "")")
    }
}

/// "Reset to default" card — a small preview of the book's OWN artwork (no palette) so the user
/// sees exactly what reverting looks like.
private struct ResetSwatch: View {
    let book: Book
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(SwatchStyle(book: book, palette: nil, name: "Default", selected: selected))
            .accessibilityLabel("Reset to default cover\(selected ? ", selected" : "")")
    }
}

/// Shared focusable swatch chrome: a portrait cover preview with the accent focus ring + a
/// selected checkmark, and the style name beneath. Mirrors `BookCardStyle`'s focus treatment
/// (accent border, lift, scale) so it feels native to the library.
private struct SwatchStyle: ButtonStyle {
    let book: Book
    /// nil → render the book's real cover (the "Default" / reset card); else force the palette.
    let palette: CoverPalette?
    /// When set, render THIS image (the user's uploaded cover) instead of palette/default artwork.
    var customImage: UIImage? = nil
    let name: String
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        Content(book: book, palette: palette, customImage: customImage,
                name: name, selected: selected, pressed: configuration.isPressed)
    }

    private struct Content: View {
        @Environment(\.isFocused) private var focused
        let book: Book
        let palette: CoverPalette?
        let customImage: UIImage?
        let name: String
        let selected: Bool
        let pressed: Bool

        private let corner: CGFloat = 18

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                ZStack(alignment: .topTrailing) {
                    preview
                        .frame(height: 230)
                        .clipShape(.rect(cornerRadius: corner))
                        .overlay(RoundedRectangle(cornerRadius: corner)
                            .strokeBorder(.white.opacity(0.16), lineWidth: 1))
                        .overlay(RoundedRectangle(cornerRadius: corner)
                            .strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(Brand.onAccent, Brand.accent)
                            .padding(10)
                    }
                }
                Text(name)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                    .lineLimit(1)
            }
            .scaleEffect(pressed ? 0.99 : 1)
            .shadow(color: (palette?.accent ?? book.accent).opacity(focused ? 0.30 : 0), radius: 22, y: 8)
            .animation(Layout.focusSpring, value: focused)
            .animation(.easeOut(duration: 0.12), value: pressed)
        }

        @ViewBuilder private var preview: some View {
            if let customImage {
                // The user's uploaded cover — fill the portrait frame, cropping like a real cover.
                Image(uiImage: customImage).resizable().scaledToFill()
            } else if let palette {
                GeneratedCover(book: book, palette: palette, showTitle: true)
            } else {
                // The reset card shows the book's TRUE default artwork — its bundled asset, its
                // imported image, or its own generated gradient. We render these directly (not via
                // CoverView) so an active override doesn't bleed into the "Default" preview.
                defaultArtwork
            }
        }

        @ViewBuilder private var defaultArtwork: some View {
            if let asset = book.coverAsset {
                Image(asset).resizable().scaledToFill()
            } else if let url = book.coverURL, let img = UIImage(contentsOfFile: url.path) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                GeneratedCover(book: book, showTitle: true)   // book's own accents, no override
            }
        }
    }
}
