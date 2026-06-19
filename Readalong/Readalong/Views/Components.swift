import SwiftUI
import CoreImage.CIFilterBuiltins

// MARK: - QR code

enum QRImage {
    static func make(_ string: String) -> Image? {
        let ctx = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = ctx.createCGImage(out, from: out.extent) else { return nil }
        return Image(decorative: cg, scale: 1).interpolation(.none)
    }
}

// MARK: - Brand mark

struct BrandMark: View {
    var size: CGFloat = 64
    var body: some View {
        Image("readalong_logo")
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: [Color(hex: 0x9CE6FF).opacity(0.65), Brand.accent.opacity(0.35)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.28)
                    .strokeBorder(.white.opacity(0.32), lineWidth: 1)
            )
            .clipShape(.rect(cornerRadius: size * 0.28))
            .shadow(color: Brand.accent.opacity(0.45), radius: size * 0.22, y: 3)
    }
}

// MARK: - Readalong wordmark tag (shown above a cover, not printed on it)

struct ReadalongTag: View {
    var size: CGFloat = 13
    var body: some View {
        // Heavy weight + wider tracking so the wordmark reads as a confident badge above the
        // cover, especially at the larger sizes used on the reading screen / library cards (#4).
        Text("READALONG")
            .font(.system(size: size, weight: .heavy))
            .tracking(size * 0.20)
            .foregroundStyle(Brand.accent)
            .accessibilityHidden(true)
    }
}

// MARK: - Glass chip

struct GlassChip: View {
    let text: String
    var systemImage: String? = nil
    var forceLight = false        // force light text (over dark scrims / images)

    var body: some View {
        HStack(spacing: 9) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: 21, weight: .semibold))
            }
            Text(text).font(.system(size: 24, weight: .medium))
        }
        .foregroundStyle(forceLight ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 22).padding(.vertical, 12)
        .glassEffect(.regular, in: .capsule)
    }
}

// MARK: - Model chip (waveform + model name)

struct ModelChip: View {
    let model: String
    var forceLight = false
    var body: some View {
        GlassChip(text: model, systemImage: "waveform", forceLight: forceLight)
    }
}

// MARK: - Cover (bundled artwork, or a generated gradient cover)

struct CoverView: View {
    let book: Book
    var width: CGFloat
    var corner: CGFloat = 26
    var flat = false                 // flush variant (no outer shadow), for use over glass
    var showTitleOverlay = true      // generated covers overlay the title; suppress where the
                                     // title is already shown alongside (reader CoverColumn)

    private var height: CGFloat { width * 1.42 }

    var body: some View {
        Group {
            // Precedence (issue #5): a user-uploaded custom image wins; then a chosen palette
            // (which re-skins to the generated gradient style — even for a book that ships
            // artwork); then the book's own artwork (bundled asset / imported image / generated).
            if let imageURL = CoverStore.imageURL(for: book.id),
               let img = UIImage(contentsOfFile: imageURL.path) {
                Image(uiImage: img).resizable().scaledToFill()
            } else if let palette = CoverStore.override(for: book.id) {
                GeneratedCover(book: book, palette: palette, showTitle: showTitleOverlay)
            } else if let asset = book.coverAsset {
                Image(asset).resizable().scaledToFill()
            } else if let url = book.coverURL, let img = UIImage(contentsOfFile: url.path) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                GeneratedCover(book: book, showTitle: showTitleOverlay)
            }
        }
        .frame(width: width, height: height)
        .clipShape(.rect(cornerRadius: corner))
        .overlay(RoundedRectangle(cornerRadius: corner)
            .strokeBorder(.white.opacity(0.16), lineWidth: 1))
        .shadow(color: .black.opacity(flat ? 0 : 0.45), radius: flat ? 0 : 28, y: flat ? 0 : 16)
    }
}

struct GeneratedCover: View {
    let book: Book
    /// Optional palette override (issue #5). When nil, the book's own accents are used, so this
    /// view renders identically to before for un-skinned books.
    var palette: CoverPalette? = nil
    var showTitle = true        // false when the title is already shown beside the cover

    private var accent: Color { palette?.accent ?? book.accent }
    private var accent2: Color { palette?.accent2 ?? book.accent2 }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                LinearGradient(colors: [accent, Color(hex: 0x141A24), Color(hex: 0x0B0E14)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [accent2.opacity(0.55), .clear],
                               center: .topTrailing, startRadius: 0, endRadius: w * 1.1)
                RadialGradient(colors: [.white.opacity(0.22), .clear],
                               center: UnitPoint(x: 0.2, y: 0.12), startRadius: 0, endRadius: w * 0.7)

                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "book.closed.fill")
                        .font(.system(size: w * 0.1, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    // Cover art carries only the title; author + the Readalong wordmark are
                    // shown alongside/above the cover, not printed on it (issue #4).
                    if showTitle {
                        Text(book.title)
                            .font(.system(size: w * 0.135, weight: .heavy))
                            .foregroundStyle(.white)
                            .lineLimit(3).minimumScaleFactor(0.6)
                    }
                }
                .padding(w * 0.12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 26)
                    .strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.45), .clear],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1.5)
            )
        }
    }
}
