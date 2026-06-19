import SwiftUI

struct SettingsView: View {
    @Environment(ThemeManager.self) private var settings
    @Environment(AudioController.self) private var c
    @State private var legalDoc: LegalDoc?
    @State private var showBackup = false
    @State private var showRestore = false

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

                    // Each non-speed setting is now a "select" row that opens a dropdown menu of
                    // options (see SelectRow). Playback speed stays a stepper below — it's a
                    // continuous nudge, not a short pick list, so a menu would be the wrong shape.
                    SelectRow(title: "Appearance", icon: "circle.lefthalf.filled",
                              options: ThemeMode.allCases.map { .init($0.label, $0, symbol: $0.symbol) },
                              selected: settings.mode) { settings.mode = $0 }

                    SelectRow(title: "Language", icon: "globe",
                              options: AppLanguage.allCases.map { .init($0.label, $0) },
                              selected: settings.appLanguage) { settings.appLanguage = $0 }

                    SelectRow(title: "Reading size", icon: "textformat.size",
                              options: ThemeManager.fontSteps.map { .init($0.0, $0.1) },
                              selected: closest(settings.fontScale)) { settings.fontScale = $0 }

                    SelectRow(title: "Reading font", icon: "textformat",
                              options: ReadingFont.allCases.map { .init($0.label, $0) },
                              selected: settings.readingFont) { settings.readingFont = $0 }

                    StepperRow(title: "Playback speed", icon: "speedometer",
                               value: String(format: "%g×", Double(c.rate)),
                               canDec: c.rate > c.minRate + 0.001, canInc: c.rate < c.maxRate - 0.001,
                               dec: { c.nudgeRate(-1) }, inc: { c.nudgeRate(1) })

                    SelectRow(title: "Skip back", icon: "gobackward",
                              options: [10, 15, 30].map { .init("\($0)s", $0, symbol: "gobackward.\($0)") },
                              selected: Int(c.skipBack)) { c.setSkipBack(Double($0)) }

                    SelectRow(title: "Skip forward", icon: "goforward",
                              options: [15, 30, 45].map { .init("\($0)s", $0, symbol: "goforward.\($0)") },
                              selected: Int(c.skipForward)) { c.setSkipForward(Double($0)) }

                    StorageSection()

                    BookmarksManagementSection()

                    BackupSection(onBackup: { showBackup = true }, onRestore: { showRestore = true })

                    LegalRowSection(onOpen: { legalDoc = $0 })

                    Label("Readalong · tvOS", systemImage: "character.book.closed.fill")
                        .font(.system(size: 24, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.top, 18)
                }
                .frame(maxWidth: 1320, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Layout.edgeH).padding(.top, 44).padding(.bottom, 70)
            }
        }
        // Sheets match the rest of the app (Import / Legal): present full-screen panels that
        // Back dismisses, so focus returns cleanly to the row that opened them.
        .sheet(item: $legalDoc) { LegalView(doc: $0) }
        .sheet(isPresented: $showBackup) { BackupSheet() }
        .sheet(isPresented: $showRestore) { RestoreSheet() }
    }

    private func closest(_ v: Double) -> Double {
        ThemeManager.fontSteps.min { abs($0.1 - v) < abs($1.1 - v) }?.1 ?? 1.0
    }
}

// MARK: - Rows

/// One choice in a `SelectRow`'s dropdown: a display label, the underlying value, and an
/// optional SF Symbol shown beside it (e.g. moon/sun for Appearance, gobackward.N for skips).
///
/// `label` is already a final, display-ready `String` — the callers pass either an enum's
/// `.label` (itself localized via `String(localized:)`) or dynamic text like "10s". It is rendered
/// `verbatim` everywhere so there's no second catalog lookup on an already-translated value.
private struct SelectOption<T: Hashable>: Identifiable {
    let label: String
    let value: T
    let symbol: String?
    init(_ label: String, _ value: T, symbol: String? = nil) {
        self.label = label; self.value = value; self.symbol = symbol
    }
    var id: T { value }
}

/// A settings row that shows the setting name + the CURRENT value with a chevron, and opens a
/// dropdown menu of options when activated. Replaces the old pill `SegmentedRow` for every
/// non-speed setting.
///
/// On tvOS a plain SwiftUI `Menu` can be finicky to focus from a scrolling list, so — matching
/// this app's other choosers (SkipIntervalPicker, LibraryBookmarks) — the menu is a presented
/// option sheet with the familiar glass + accent-focus look. Picking an option fires `onSelect`
/// (preserving every existing binding) and dismisses, returning focus to the row.
private struct SelectRow<T: Hashable>: View {
    @Environment(\.colorScheme) private var scheme
    let title: LocalizedStringKey
    let icon: String
    let options: [SelectOption<T>]
    let selected: T
    let onSelect: (T) -> Void
    @State private var presenting = false

    /// Display label for the currently-selected value (falls back to em dash if it's not in the
    /// list, which shouldn't happen but keeps the row honest).
    private var currentLabel: String {
        options.first { $0.value == selected }?.label ?? "—"
    }

    var body: some View {
        RowShell(title: title, icon: icon) {
            // The whole "value + chevron" control is the button that opens the menu.
            Button { presenting = true } label: { Color.clear }
                .buttonStyle(SelectValueStyle(value: currentLabel))
                // Compose the localized title (Text(key)) with the already-resolved current value.
                .accessibilityLabel(Text(title) + Text(verbatim: ": \(currentLabel)"))
                .accessibilityHint("Opens a menu of choices")
        }
        // Present the option list as a sheet (Back dismisses), consistent with the app's other
        // pickers; focus returns to this row afterwards.
        .sheet(isPresented: $presenting) {
            SelectMenuSheet(title: title, icon: icon, options: options, selected: selected) {
                onSelect($0)
                presenting = false
            }
        }
    }
}

/// The "current value + chevron" pill shown on the right of a `SelectRow`. Mirrors the glass /
/// focus treatment of `IconGlassButton` so it sits naturally beside the other rows.
private struct SelectValueStyle: ButtonStyle {
    let value: String
    func makeBody(configuration: Configuration) -> some View {
        Content(value: value, pressed: configuration.isPressed)
    }
    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let value: String
        let pressed: Bool
        var body: some View {
            HStack(spacing: 12) {
                Text(verbatim: value)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(focused ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
            }
            .padding(.horizontal, 24)
            .frame(height: 64)
            .frame(minWidth: 180)
            .background(scheme.controlFill, in: .capsule)
            .overlay(Capsule().strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
            .scaleEffect(pressed ? 1.04 : (focused ? 1.08 : 1))
            .shadow(color: .black.opacity(focused ? 0.4 : 0), radius: focused ? 20 : 0, y: 6)
            .animation(Layout.focusSpring, value: focused)
            .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}

/// The dropdown menu itself: a presented list of options with the current one check-marked.
/// Generic over the value type so one sheet serves every `SelectRow`. Modeled on
/// `SkipIntervalPicker` (BackgroundBlooms, Back-to-dismiss, glass rows with the accent ring).
private struct SelectMenuSheet<T: Hashable>: View {
    @Environment(\.dismiss) private var dismiss
    let title: LocalizedStringKey
    let icon: String
    let options: [SelectOption<T>]
    let selected: T
    let onPick: (T) -> Void

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(spacing: 26) {
                VStack(spacing: 6) {
                    Label(title, systemImage: icon)
                        .font(.system(size: 44, weight: .bold)).foregroundStyle(.primary)
                    Text("Choose an option")
                        .font(.system(size: 24, weight: .medium)).foregroundStyle(.secondary)
                }
                VStack(spacing: 14) {
                    ForEach(options) { opt in
                        SelectMenuRow(label: opt.label, symbol: opt.symbol,
                                      selected: opt.value == selected) {
                            onPick(opt.value)
                            dismiss()
                        }
                    }
                }
                .frame(maxWidth: 560)
                // One focus region so DOWN steps through the options cleanly.
                .focusSection()
            }
            .padding(.horizontal, Layout.edgeH).padding(.top, 50).padding(.bottom, 60)
        }
        .onExitCommand { dismiss() }
    }
}

/// One row in a `SelectMenuSheet`: optional symbol + label, with a checkmark on the current pick.
private struct SelectMenuRow: View {
    let label: String
    let symbol: String?
    let selected: Bool
    let onPick: () -> Void
    var body: some View {
        Button(action: onPick) { Color.clear }
            .buttonStyle(SelectMenuRowStyle(label: label, symbol: symbol, selected: selected))
            .accessibilityLabel(label)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SelectMenuRowStyle: ButtonStyle {
    let label: String
    let symbol: String?
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        Content(label: label, symbol: symbol, selected: selected, pressed: configuration.isPressed)
    }
    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let label: String
        let symbol: String?
        let selected: Bool
        let pressed: Bool
        var body: some View {
            HStack(spacing: 16) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(selected ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
                        .frame(width: 34)
                }
                Text(verbatim: label)
                    .font(.system(size: 28, weight: selected ? .bold : .medium))
                    .foregroundStyle(selected ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                Spacer(minLength: 16)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 24, weight: .bold)).foregroundStyle(Brand.accent)
                }
            }
            .padding(.horizontal, 28).frame(height: 70)
            .frame(maxWidth: .infinity)
            .background(scheme.controlFill, in: .capsule)
            .overlay(Capsule().strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
            .scaleEffect(pressed ? 0.99 : (focused ? 1.04 : 1))
            .animation(Layout.focusSpring, value: focused)
            .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}

private struct StepperRow: View {
    let title: LocalizedStringKey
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
                Text(verbatim: value).font(.system(size: 28, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(.primary).frame(minWidth: 110)
                IconGlassButton(system: "plus") { inc() }.disabled(!canInc)
            }
        }
    }
}

private struct RowShell<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: LocalizedStringKey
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

// MARK: - Legal (Terms of Service + Privacy Policy)

/// Card with two glass buttons that open the legal documents as sheets. Required for the
/// App Store; kept on-brand by leaning on the same panel/IconGlassButton look as Storage.
private struct LegalRowSection: View {
    @Environment(\.colorScheme) private var scheme
    let onOpen: (LegalDoc) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 24) {
                Label("Legal", systemImage: "doc.text")
                    .font(.system(size: 30, weight: .semibold)).foregroundStyle(.primary)
                Spacer(minLength: 24)
                HStack(spacing: 14) {
                    IconGlassButton(system: "checkmark.shield", label: "Terms") { onOpen(.terms) }
                    IconGlassButton(system: "hand.raised", label: "Privacy") { onOpen(.privacy) }
                }
            }
            Text("Readalong is open-source and stores your data on your own device. Read the full Terms of Service and Privacy Policy here.")
                .font(.system(size: 22)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 34).padding(.vertical, 26)
        .background(scheme.panelFill, in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(scheme.hairline, lineWidth: 1))
        // One focus region so a DOWN press from any control above lands on a button here.
        .focusSection()
    }
}

// MARK: - Backup & Restore (keep data off servers — on-device, self-contained)

/// Card with two glass buttons opening the Backup / Restore sheets. Mirrors StorageSection's
/// card pattern so it sits naturally alongside it.
private struct BackupSection: View {
    @Environment(\.colorScheme) private var scheme
    let onBackup: () -> Void
    let onRestore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 24) {
                Label("Backup & Restore", systemImage: "arrow.up.arrow.down.circle")
                    .font(.system(size: 30, weight: .semibold)).foregroundStyle(.primary)
                Spacer(minLength: 24)
                HStack(spacing: 14) {
                    IconGlassButton(system: "square.and.arrow.up", label: "Back Up") { onBackup() }
                    IconGlassButton(system: "square.and.arrow.down", label: "Restore") { onRestore() }
                }
            }
            Text("Back up your progress, bookmarks, and settings. When iCloud is on, the backup goes to your own iCloud Drive, so you can restore it on another Apple TV signed in to the same account — otherwise it's saved on this device. Either way, your data stays in your hands.")
                .font(.system(size: 22)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 34).padding(.vertical, 26)
        .background(scheme.panelFill, in: .rect(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
    }
}

// MARK: - Backup sheet

/// Writes the backup file on appear, then shows a summary (N books, M bookmarks). The backup
/// goes to the user's iCloud Drive when available (so it syncs to their other devices) and
/// otherwise to local Caches. If the payload is small enough to encode, a QR code lets you
/// capture it off-screen; otherwise we show where it was saved (tvOS has no file browser, so
/// this is the honest fallback).
private struct BackupSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var summary = BackupStore.Summary(books: 0, bookmarks: 0)
    @State private var json = Data()
    @State private var savedPath: String?
    @State private var destination: BackupStore.Destination?
    @State private var error: String?

    // QR (correction level "M") tops out around ~2 KB; above that the image won't generate,
    // so only offer it for small backups and fall back to the path for big ones.
    private var qrImage: Image? {
        guard json.count <= 1800, let s = String(data: json, encoding: .utf8) else { return nil }
        return QRImage.make(s)
    }

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Backup").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
                    Text(destination == .iCloud ? "Saved to your iCloud Drive"
                         : destination == .local ? "Saved on this Apple TV"
                         : "Saving your data…")
                        .font(.system(size: 26)).foregroundStyle(.secondary)
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 24)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(alignment: .top, spacing: 56) {
                        VStack(alignment: .leading, spacing: 18) {
                            Label("Backup saved", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 26, weight: .semibold)).foregroundStyle(Brand.accent)
                            Text("\(summary.books) book\(summary.books == 1 ? "" : "s") · \(summary.bookmarks) bookmark\(summary.bookmarks == 1 ? "" : "s")")
                                .font(.system(size: 24, weight: .medium)).foregroundStyle(.primary)

                            if destination == .iCloud {
                                Label("Saved to your iCloud Drive", systemImage: "icloud.fill")
                                    .font(.system(size: 22, weight: .semibold)).foregroundStyle(.secondary)
                                    .padding(.top, 2)
                            }

                            if let savedPath {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(destination == .iCloud ? "IN ICLOUD DRIVE" : "ON THIS DEVICE")
                                        .font(.system(size: 18, weight: .bold)).tracking(1.5)
                                        .foregroundStyle(.secondary)
                                    Text(savedPath)
                                        .font(.system(size: 22, weight: .medium, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.top, 4)
                            }

                            Text(detailText)
                                .font(.system(size: 20)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if let qr = qrImage {
                            qr.resizable().frame(width: 320, height: 320)
                                .padding(22).background(.white).clipShape(.rect(cornerRadius: 26))
                                .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
                        }
                    }
                }

                Spacer()
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(.glassProminent).tint(Brand.accent)
                        .font(.system(size: 28, weight: .semibold))
                }
            }
            .padding(70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onExitCommand { dismiss() }
        .onAppear(perform: writeBackup)
    }

    /// Closing line under the summary: tailored to where the backup landed (iCloud syncs across
    /// devices) and whether a QR is offered for small payloads.
    private var detailText: String {
        switch destination {
        case .iCloud:
            return qrImage != nil
                ? "Scan the code to capture this backup, or restore it on any of your devices signed in to the same iCloud."
                : "This backup syncs through your iCloud — restore it on another device by opening Settings › Restore there."
        default:
            return qrImage != nil
                ? "Scan the code to capture this backup, or restore it later from this device."
                : "This backup is large; it lives in the file above. Restore it later from this device."
        }
    }

    private func writeBackup() {
        // Writing may touch the iCloud ubiquity container (first-time setup can block), so do the
        // file write off the main thread, then publish the result back on the main actor.
        Task {
            do {
                let (url, data, dest) = try await Task.detached(priority: .userInitiated) {
                    try BackupStore.writeBackupFile()
                }.value
                let sum = BackupStore.summary(of: BackupStore.makeEnvelope())
                await MainActor.run {
                    json = data
                    summary = sum
                    savedPath = url.path
                    destination = dest
                }
            } catch {
                await MainActor.run {
                    self.error = "Couldn't write the backup file: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Restore sheet

/// Restore from a saved backup — the one in the user's iCloud (so a backup made on another
/// device flows here) or on this device — or by pasting a backup JSON string (tvOS on-screen
/// keyboard). Validates via `BackupStore.restore`, and on success confirms + posts the refresh
/// notification (and `restore` re-seeds the user's iCloud so the restored data wins later
/// merges). Some restored values (resume position, theme) fully take effect on the next launch —
/// we say so rather than fake it.
private struct RestoreSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @State private var pasted = ""
    @State private var done: BackupStore.Summary?
    @State private var error: String?
    /// A backup we found already saved (iCloud or local), discovered on appear; enables the
    /// one-tap "Restore saved backup" path. `nil` until the lookup finishes / when none exists.
    @State private var saved: (data: Data, destination: BackupStore.Destination)?

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Restore").font(.system(size: 52, weight: .bold)).foregroundStyle(.primary)
                    Text("Bring your data back from a backup")
                        .font(.system(size: 26)).foregroundStyle(.secondary)
                }

                if let done {
                    VStack(alignment: .leading, spacing: 14) {
                        Label("Restore complete", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 28, weight: .semibold)).foregroundStyle(Brand.accent)
                        Text("Restored \(done.books) book\(done.books == 1 ? "" : "s") · \(done.bookmarks) bookmark\(done.bookmarks == 1 ? "" : "s").")
                            .font(.system(size: 24, weight: .medium)).foregroundStyle(.primary)
                        Text("Your library and bookmarks are back. Your resume position and appearance settings finish applying the next time you open Readalong.")
                            .font(.system(size: 22)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 18) {
                        // Fast path: restore the backup we already have on hand (iCloud preferred).
                        if let saved {
                            VStack(alignment: .leading, spacing: 12) {
                                Label(saved.destination == .iCloud ? "Found a backup in your iCloud" : "Found a backup on this device",
                                      systemImage: saved.destination == .iCloud ? "icloud.fill" : "internaldrive.fill")
                                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(.primary)
                                Button {
                                    restore(saved.data)
                                } label: {
                                    Label(saved.destination == .iCloud ? "Restore from iCloud" : "Restore saved backup",
                                          systemImage: "square.and.arrow.down")
                                }
                                .buttonStyle(.glassProminent).tint(Brand.accent)
                                .font(.system(size: 26, weight: .semibold))
                            }
                            .padding(.bottom, 4)
                        }

                        Text(saved != nil ? "Or paste a backup JSON, then choose Restore."
                                          : "Paste the backup JSON, then choose Restore.")
                            .font(.system(size: 24)).foregroundStyle(.primary)
                        TextField("Backup JSON", text: $pasted, axis: .vertical)
                            .textFieldStyle(.plain)
                            .font(.system(size: 22, design: .monospaced))
                            .lineLimit(3...8)
                            .padding(20)
                            .background(scheme.controlFill, in: .rect(cornerRadius: 20))
                            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(scheme.hairline, lineWidth: 1))

                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 22)).foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Button {
                            restore(Data(pasted.utf8))
                        } label: {
                            Label("Restore", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.glassProminent).tint(Brand.accent)
                        .font(.system(size: 26, weight: .semibold))
                        .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    // One focus region so a DOWN press moves cleanly between the saved-backup
                    // button, the paste field, and Restore.
                    .focusSection()
                }

                Spacer()
                HStack {
                    Spacer()
                    Button(done != nil ? "Done" : "Cancel") { dismiss() }
                        .buttonStyle(.glassProminent).tint(Brand.accent)
                        .font(.system(size: 28, weight: .semibold))
                }
            }
            .padding(70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onExitCommand { dismiss() }
        .task {
            // Look for an existing backup off the main thread (touches the iCloud container), then
            // surface the one-tap restore button if one is found.
            let found = await Task.detached(priority: .userInitiated) { BackupStore.readSavedBackup() }.value
            saved = found
        }
    }

    private func restore(_ data: Data) {
        error = nil
        do {
            let summary = try BackupStore.restore(from: data)
            library.reload()        // bring the restored books into the library immediately
            done = summary
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Storage management (delete uploaded books to free space)

private func byteString(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
}

/// A snapshot of the device's volume capacity, used to draw the storage bar. `total` is the
/// volume's total bytes; `available` is the free space the OS reports for the volume.
/// `nil`-returning lookups are handled by the caller (we hide the bar rather than show fake
/// numbers).
private struct DeviceCapacity {
    let total: Int64
    let available: Int64
    /// Bytes in use = total − available (clamped ≥ 0 in case the OS reports odd transient values).
    var used: Int64 { max(0, total - available) }

    /// Query the volume backing our Caches directory (where imported books + backups live, the
    /// storage the user can actually affect from here). Returns `nil` if the OS doesn't surface
    /// the capacity keys (older devices / unusual volumes) so the UI can degrade gracefully.
    ///
    /// Note: `volumeAvailableCapacityForImportantUsageKey` (the figure Apple recommends elsewhere)
    /// is **unavailable on tvOS**, so we use the plain `.volumeAvailableCapacityKey`, which is the
    /// supported way to read free space on Apple TV.
    static func current() -> DeviceCapacity? {
        // Use the Caches dir's volume — that's the same volume the app writes to; querying it
        // (rather than "/") keeps the numbers meaningful for what Storage manages here.
        let probe = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        guard let v = try? probe.resourceValues(forKeys: keys),
              let total = v.volumeTotalCapacity, total > 0 else { return nil }
        let available = v.volumeAvailableCapacity.map(Int64.init) ?? 0
        return DeviceCapacity(total: Int64(total), available: available)
    }
}

/// Horizontal capacity bar: the full track is the device's total space; a filled portion shows
/// space in use, and within that, Readalong's own footprint is highlighted in the brand accent
/// (so the user sees how much of the used space is *this* app). Labels below give human-readable
/// "X used of Y" and "Readalong: Z". Shown only when the OS reports capacity (see DeviceCapacity).
private struct CapacityBar: View {
    @Environment(\.colorScheme) private var scheme
    let capacity: DeviceCapacity
    /// Readalong's own on-device footprint (sum of imported-book sizes), highlighted within "used".
    let appBytes: Int64

    var body: some View {
        // Fractions of the whole bar. App footprint is drawn as a slice of the used portion, so
        // clamp it to never exceed "used" (and the whole bar never exceeds 1).
        let usedFrac = capacity.total > 0 ? Double(capacity.used) / Double(capacity.total) : 0
        let appFrac  = capacity.total > 0 ? min(usedFrac, Double(appBytes) / Double(capacity.total)) : 0

        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    // Track = total capacity.
                    Capsule().fill(scheme.trackFill)
                    // Used (everything on the device) in a neutral fill…
                    Capsule().fill(scheme.controlFill)
                        .frame(width: max(0, min(w, w * usedFrac)))
                    // …with Readalong's slice highlighted in the accent on top.
                    Capsule().fill(Brand.accent)
                        .frame(width: max(0, min(w, w * appFrac)))
                }
            }
            .frame(height: 22)

            // Legend: total used vs capacity, plus this app's share (accent swatch).
            HStack(spacing: 18) {
                Text("\(byteString(capacity.used)) used of \(byteString(capacity.total))")
                    .font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary)
                if appBytes > 0 {
                    HStack(spacing: 8) {
                        Circle().fill(Brand.accent).frame(width: 14, height: 14)
                        Text("Readalong \(byteString(appBytes))")
                            .font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Text("\(byteString(capacity.available)) free")
                    .font(.system(size: 20, weight: .semibold)).foregroundStyle(Brand.accent2)
            }
        }
    }
}

private struct StorageSection: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(LibraryStore.self) private var library
    @Environment(AudioController.self) private var c
    @State private var sizes: [String: Int64] = [:]
    @State private var pendingDelete: Book?
    /// Device volume capacity, queried on appear; `nil` while loading or when the OS doesn't
    /// surface it (we simply omit the bar then).
    @State private var capacity: DeviceCapacity?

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

            // Device capacity bar (used vs total, with Readalong's share highlighted). Hidden
            // entirely when the OS doesn't report capacity, so we never show invented numbers.
            if let capacity {
                CapacityBar(capacity: capacity, appBytes: totalBytes)
                    .padding(.top, 2)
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
        // Volume-capacity lookup can touch the filesystem; do it off the main thread, then publish.
        .task {
            let cap = await Task.detached(priority: .utility) { DeviceCapacity.current() }.value
            capacity = cap
        }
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
