import SwiftUI

// MARK: - Text fields (tvOS on-screen keyboard friendly)

/// A glass-styled text field for the Create tab.
///
/// On tvOS, focusing a `TextField` brings up the full-screen keyboard (and the user can pair a
/// Continuity / phone keyboard). For the API key we use `secure: true` (a `SecureField`) so the
/// key isn't shown in plaintext on a TV in the living room — note that the on-screen keyboard
/// still reveals characters as they're entered (that's the OS keyboard, not something we can mask),
/// which is why this is "secure-ish": the field's stored display is dotted, but entry is visible.
struct SecureishField: View {
    @Environment(\.colorScheme) private var scheme
    /// Placeholder shown when empty. A string literal at the call site is a `LocalizedStringKey`,
    /// so prompts like "Book title" / "Author" resolve through the catalog.
    let placeholder: LocalizedStringKey
    @Binding var text: String
    var secure = false

    var body: some View {
        Group {
            if secure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
        }
        .textFieldStyle(.plain)
        .font(.system(size: 24, design: .monospaced))
        .padding(20)
        .background(scheme.controlFill, in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(scheme.hairline, lineWidth: 1))
    }
}

// MARK: - Selectable chips (wrapping)

/// A wrapping row of selectable chips (used for preset voices and design-prompt presets). Generic
/// over the item type; the caller supplies a label and selection test/handler. Uses a flexible
/// `Layout`-free wrap via `WrapHStack` below so it lays out cleanly at TV width.
struct FlowChips<Item: Identifiable>: View {
    let items: [Item]
    let isSelected: (Item) -> Bool
    let onTap: (Item) -> Void
    let label: (Item) -> String

    var body: some View {
        WrapHStack(spacing: 14, runSpacing: 14) {
            ForEach(items) { item in
                SelectableChip(text: label(item), selected: isSelected(item)) { onTap(item) }
            }
        }
    }
}

/// One selectable glass chip with the app's accent-focus treatment.
struct SelectableChip: View {
    let text: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(ChipStyle(text: text, selected: selected))
            .accessibilityLabel(text)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ChipStyle: ButtonStyle {
    let text: String
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        Content(text: text, selected: selected, pressed: configuration.isPressed)
    }
    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let text: String
        let selected: Bool
        let pressed: Bool
        var body: some View {
            HStack(spacing: 10) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(Brand.onAccent)
                }
                // `text` is already display-ready (a localized enum label, a designed-preset title,
                // or a dynamic voice name) — render verbatim so it isn't looked up again.
                Text(verbatim: text)
                    .font(.system(size: 22, weight: selected ? .bold : .medium))
                    .foregroundStyle(selected ? AnyShapeStyle(Brand.onAccent) : AnyShapeStyle(.primary))
                    .lineLimit(1)
            }
            .padding(.horizontal, 22).frame(height: 60)
            .background(selected ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(scheme.controlFill),
                        in: .capsule)
            .overlay(Capsule().strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
            .scaleEffect(pressed ? 1.03 : (focused ? 1.08 : 1))
            .animation(Layout.focusSpring, value: focused)
            .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}

// MARK: - Simple wrapping HStack

/// A minimal flow layout that wraps its children onto multiple rows — used by `FlowChips` so a
/// list of voice/prompt chips wraps at TV width instead of overflowing. Uses SwiftUI's `Layout`
/// protocol (tvOS 16+), keeping the wrap logic self-contained and dependency-free.
///
/// Note: fully-qualified `SwiftUI.Layout` because the app already has an `enum Layout` (Theme.swift)
/// which would otherwise shadow the protocol name here.
struct WrapHStack: SwiftUI.Layout {
    var spacing: CGFloat = 12
    var runSpacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0, rowWidth + spacing + size.width > maxWidth {
                totalHeight += rowHeight + runSpacing
                totalWidth = max(totalWidth, rowWidth)
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth += (rowWidth > 0 ? spacing : 0) + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        totalHeight += rowHeight
        totalWidth = max(totalWidth, rowWidth)
        return CGSize(width: min(totalWidth, maxWidth), height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width - bounds.minX > maxWidth {
                x = bounds.minX
                y += rowHeight + runSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Shared sheet scaffolding

/// Standard header used at the top of the Create sheets (title + subtitle), matching Settings.
struct SheetHeader: View {
    /// Title/subtitle localize through the catalog. Call sites that interpolate dynamic data
    /// (e.g. a book or voice name) form a localizable format with a `%@` placeholder.
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 48, weight: .bold)).foregroundStyle(.primary)
            Text(subtitle).font(.system(size: 24)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A warning callout (amber) for the "clone quality depends on a clean sample" style notes.
///
/// Two initializers: the default takes a `LocalizedStringKey` so static literals localize through
/// the catalog; `init(verbatim:)` takes an already-built runtime string (e.g. a coverage warning
/// carrying dynamic page/char counts) and shows it as-is without a catalog lookup.
struct WarningNote: View {
    private let label: Label<Text, Image>

    init(_ text: LocalizedStringKey) {
        label = Label(text, systemImage: "exclamationmark.triangle.fill")
    }
    init(verbatim text: String) {
        label = Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
    }

    var body: some View {
        label
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(Color(hex: 0xFFD479))
            .fixedSize(horizontal: false, vertical: true)
    }
}
