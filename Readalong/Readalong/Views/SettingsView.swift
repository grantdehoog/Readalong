import SwiftUI

struct SettingsView: View {
    @Environment(ThemeManager.self) private var settings
    @Environment(AudioController.self) private var c

    var body: some View {
        ZStack {
            BackgroundBlooms()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Settings").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
                        Text("Appearance and playback").font(.system(size: 26)).foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 16)

                    SegmentedRow(title: "Appearance", icon: "circle.lefthalf.filled",
                                 options: ThemeMode.allCases.map { ($0.label, $0) },
                                 selected: settings.mode) { settings.mode = $0 }

                    SegmentedRow(title: "Reading size", icon: "textformat.size",
                                 options: ThemeManager.fontSteps,
                                 selected: closest(settings.fontScale)) { settings.fontScale = $0 }

                    StepperRow(title: "Playback speed", icon: "speedometer",
                               value: String(format: "%g×", Double(c.rate)),
                               canDec: c.rate > c.minRate + 0.001, canInc: c.rate < c.maxRate - 0.001,
                               dec: { c.nudgeRate(-1) }, inc: { c.nudgeRate(1) })

                    SegmentedRow(title: "Skip back", icon: "gobackward",
                                 options: [10, 15, 30].map { ("\($0)s", $0) },
                                 selected: Int(c.skipBack)) { c.skipBack = Double($0) }

                    SegmentedRow(title: "Skip forward", icon: "goforward",
                                 options: [15, 30, 45].map { ("\($0)s", $0) },
                                 selected: Int(c.skipForward)) { c.skipForward = Double($0) }

                    StorageSection()

                    Label("Readalong · tvOS", systemImage: "character.book.closed.fill")
                        .font(.system(size: 24, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.top, 18)
                }
                .frame(maxWidth: 1320, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Layout.edgeH).padding(.top, 44).padding(.bottom, 70)
            }
        }
    }

    private func closest(_ v: Double) -> Double {
        ThemeManager.fontSteps.min { abs($0.1 - v) < abs($1.1 - v) }?.1 ?? 1.0
    }
}

// MARK: - Rows

private struct SegmentedRow<T: Hashable>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let icon: String
    let options: [(String, T)]
    let selected: T
    let onSelect: (T) -> Void

    var body: some View {
        RowShell(title: title, icon: icon) {
            HStack(spacing: 14) {
                ForEach(options, id: \.1) { opt in
                    SegPill(label: opt.0, selected: opt.1 == selected) { onSelect(opt.1) }
                }
            }
        }
    }
}

private struct StepperRow: View {
    let title: String
    let icon: String
    let value: String
    let canDec: Bool
    let canInc: Bool
    let dec: () -> Void
    let inc: () -> Void

    var body: some View {
        RowShell(title: title, icon: icon) {
            HStack(spacing: 18) {
                IconGlassButton(system: "minus") { dec() }.disabled(!canDec)
                Text(value).font(.system(size: 28, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(.primary).frame(minWidth: 110)
                IconGlassButton(system: "plus") { inc() }.disabled(!canInc)
            }
        }
    }
}

private struct RowShell<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let icon: String
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 24) {
            Label(title, systemImage: icon)
                .font(.system(size: 30, weight: .semibold)).foregroundStyle(.primary)
            Spacer(minLength: 24)
            content
        }
        .padding(.horizontal, 34).padding(.vertical, 22)
        .background(scheme.panelFill, in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(scheme.hairline, lineWidth: 1))
    }
}

// MARK: - Storage management (delete uploaded books to free space)

private func byteString(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
}

private struct StorageSection: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(LibraryStore.self) private var library
    @Environment(AudioController.self) private var c
    @State private var sizes: [String: Int64] = [:]
    @State private var pendingDelete: Book?

    private var imported: [Book] { library.books.filter(\.isImported) }
    private var totalBytes: Int64 { imported.reduce(0) { $0 + (sizes[$1.id] ?? 0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 24) {
                Label("Storage", systemImage: "internaldrive")
                    .font(.system(size: 30, weight: .semibold)).foregroundStyle(.primary)
                Spacer(minLength: 24)
                if !imported.isEmpty {
                    Text("\(byteString(totalBytes)) · \(imported.count) book\(imported.count == 1 ? "" : "s")")
                        .font(.system(size: 22, weight: .medium)).foregroundStyle(.secondary)
                }
            }

            if imported.isEmpty {
                Text("Books you add over Wi-Fi are stored on this Apple TV and appear here, so you can delete them to free up space.")
                    .font(.system(size: 22)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 12) {
                    ForEach(imported) { book in
                        StorageRow(book: book, size: sizes[book.id] ?? 0) { pendingDelete = book }
                    }
                }
            }
        }
        .padding(.horizontal, 34).padding(.vertical, 26)
        .background(scheme.panelFill, in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(scheme.hairline, lineWidth: 1))
        // Treat Storage as one focus region so a DOWN press from *any* "Skip forward"
        // option (even the far-left "15s") drops into the first Delete button instead of
        // failing the search because no control sits directly in that vertical corridor.
        .focusSection()
        .onAppear(perform: refreshSizes)
        .alert("Delete “\(pendingDelete?.title ?? "")”?",
               isPresented: Binding(get: { pendingDelete != nil },
                                    set: { if !$0 { pendingDelete = nil } }),
               presenting: pendingDelete) { book in
            Button("Delete", role: .destructive) { delete(book) }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("This removes the audio and text from this Apple TV. You can upload it again later.")
        }
    }

    private func refreshSizes() {
        var m: [String: Int64] = [:]
        for b in imported { m[b.id] = ImportedBooks.size(of: b) }
        sizes = m
    }

    private func delete(_ book: Book) {
        if c.book == book { c.pause() }      // stop playback if we're deleting the loaded book
        library.removeImported(book)
        pendingDelete = nil
        refreshSizes()
    }
}

private struct StorageRow: View {
    @Environment(\.colorScheme) private var scheme
    let book: Book
    let size: Int64
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title).font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.primary).lineLimit(1)
                Text("\(book.chapters.count) chapter\(book.chapters.count == 1 ? "" : "s") · \(byteString(size))")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 16)
            IconGlassButton(system: "trash", label: "Delete") { onDelete() }
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
        .background(scheme.controlFill, in: .rect(cornerRadius: 20))
    }
}

private struct SegPill: View {
    let label: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(SegStyle(label: label, selected: selected))
    }
}

private struct SegStyle: ButtonStyle {
    let label: String
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        SegContent(label: label, selected: selected, pressed: configuration.isPressed)
    }
    struct SegContent: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let label: String; let selected: Bool; let pressed: Bool
        var body: some View {
            Text(label)
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(selected ? AnyShapeStyle(Brand.onAccent) : AnyShapeStyle(.primary))
                .padding(.horizontal, 26).padding(.vertical, 14)
                .background(selected ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(scheme.controlFill),
                            in: .capsule)
                .overlay(Capsule().strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
                .scaleEffect(pressed ? 1.04 : (focused ? 1.09 : 1))
                .animation(Layout.focusSpring, value: focused)
                .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}
