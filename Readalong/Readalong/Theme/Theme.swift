import SwiftUI

// MARK: - Brand constants (fixed across themes)

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red:   Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue:  Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

enum Brand {
    static let accent  = Color(hex: 0x65D1FF)   // cyan
    static let accent2 = Color(hex: 0xB6F09C)   // green
    static let onAccent = Color(hex: 0x04131B)  // dark glyph on accent fills
}

// MARK: - Theme manager (manual light/dark)

enum ThemeMode: String, CaseIterable, Identifiable {
    case dark, light
    var id: String { rawValue }
    var label: String { self == .dark ? "Dark" : "Light" }
    var symbol: String { self == .dark ? "moon.stars.fill" : "sun.max.fill" }
}

@MainActor
@Observable
final class ThemeManager {
    var mode: ThemeMode { didSet { persist() } }
    /// Reading-text size multiplier (0.8 … 1.4).
    var fontScale: Double { didSet { persist() } }

    init(_ mode: ThemeMode = .dark) {
        let d = UserDefaults.standard
        self.mode = ThemeMode(rawValue: d.string(forKey: "themeMode") ?? "") ?? mode
        let fs = d.double(forKey: "fontScale")
        self.fontScale = fs > 0 ? fs : 1.0
    }

    var colorScheme: ColorScheme { mode == .dark ? .dark : .light }
    func toggle() { mode = (mode == .dark) ? .light : .dark }

    static let fontSteps: [(String, Double)] = [("S", 0.85), ("M", 1.0), ("L", 1.18), ("XL", 1.38)]

    private func persist() {
        UserDefaults.standard.set(mode.rawValue, forKey: "themeMode")
        UserDefaults.standard.set(fontScale, forKey: "fontScale")
    }
}

// MARK: - Scheme-aware surface helpers

extension ColorScheme {
    var isDark: Bool { self == .dark }

    /// Translucent fill for the reading panel / large surfaces.
    var panelFill: Color { isDark ? Color(hex: 0x111218).opacity(0.55) : .white.opacity(0.62) }
    /// Hairline strokes around surfaces.
    var hairline: Color { (isDark ? Color.white : Color.black).opacity(0.12) }
    /// Subtle control fill (skip buttons, speed pill) that works on glass in both modes.
    var controlFill: Color { (isDark ? Color.white : Color.black).opacity(0.14) }
    /// Scrubber track behind the filled portion.
    var trackFill: Color { (isDark ? Color.white : Color.black).opacity(0.20) }
}

// MARK: - Layout constants (tvOS HIG, 1920x1080)

enum Layout {
    static let edgeH: CGFloat = 80
    static let edgeV: CGFloat = 60
    static let cardGap: CGFloat = 48
    static let focusSpring: Animation = .spring(response: 0.34, dampingFraction: 0.8)
}

// MARK: - Signature background (cyan + green blooms, theme-aware)

struct BackgroundBlooms: View {
    @Environment(\.colorScheme) private var scheme
    var dimmed = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: scheme.isDark
                    ? [Color(hex: 0x07080A), Color(hex: 0x111318), Color(hex: 0x07080B)]
                    : [Color(hex: 0xE7EFF8), Color(hex: 0xC2D2E6), Color(hex: 0xD0DEEC)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Brand.accent.opacity(scheme.isDark ? 0.20 : 0.42), .clear],
                           center: UnitPoint(x: 0.80, y: 0.14), startRadius: 0, endRadius: 820)
            RadialGradient(colors: [Brand.accent2.opacity(scheme.isDark ? 0.16 : 0.36), .clear],
                           center: UnitPoint(x: 0.16, y: 0.88), startRadius: 0, endRadius: 760)
            if !scheme.isDark {
                RadialGradient(colors: [Color(hex: 0x7FA8D8).opacity(0.22), .clear],
                               center: .center, startRadius: 200, endRadius: 1100)
            }
            // Always present so the focus-mode dim animates its opacity (no pop / flash).
            (scheme.isDark ? Color.black : Color(hex: 0x05070B)).opacity(dimmed ? 0.55 : 0)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Utilities

func formatTime(_ seconds: Double) -> String {
    let total = Int(max(0, seconds.isFinite ? seconds : 0))
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

/// Read a `key=value` launch argument (used for deterministic screenshots).
func launchArg(_ key: String) -> String? {
    ProcessInfo.processInfo.arguments
        .first { $0.hasPrefix("\(key)=") }
        .map { String($0.dropFirst(key.count + 1)) }
}
