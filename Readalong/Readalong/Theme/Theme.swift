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
    var label: String { self == .dark ? String(localized: "Dark") : String(localized: "Light") }
    var symbol: String { self == .dark ? "moon.stars.fill" : "sun.max.fill" }
}

// MARK: - Reading typeface

/// Typeface used for the synced reading text. `openDyslexic` ships the SIL-OFL
/// OpenDyslexic faces (heavier baselines + weighted bottoms) which many dyslexic
/// readers find easier to track — the single highest-value accessibility choice here.
enum ReadingFont: String, CaseIterable, Identifiable {
    case system, serif, openDyslexic
    var id: String { rawValue }
    /// Short label for the segmented picker (kept tight so the row never wraps).
    var label: String {
        switch self {
        case .system:       return String(localized: "System")
        case .serif:        return String(localized: "Serif")
        case .openDyslexic: return String(localized: "Dyslexic")
        }
    }
}

// MARK: - In-app UI language override

/// Per-app interface language. `system` follows the device language; every other case redirects
/// the running app's string lookups to that language's catalog *immediately* (see
/// `LanguageBundle`) AND writes Apple's per-app `AppleLanguages` override so the next cold launch
/// and the system formatters agree. No relaunch is required to see the UI change.
///
/// Native names stay untranslated (a language is always listed in its own script, the platform
/// convention); only "System" and "English" localize so they read naturally in the active UI.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case en
    case es
    case zhHans = "zh-Hans"
    case fr
    case de
    case ptBR = "pt-BR"
    case it
    case ja
    case ko
    case ru
    case hi

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return String(localized: "System")
        case .en:     return String(localized: "English")
        case .es:     return "Español"
        case .zhHans: return "中文"
        case .fr:     return "Français"
        case .de:     return "Deutsch"
        case .ptBR:   return "Português"
        case .it:     return "Italiano"
        case .ja:     return "日本語"
        case .ko:     return "한국어"
        case .ru:     return "Русский"
        case .hi:     return "हिन्दी"
        }
    }

    /// The language code handed to `LanguageBundle` / `AppleLanguages`. `nil` for "System" so the
    /// device language wins (no override, no redirect).
    var code: String? { self == .system ? nil : rawValue }

    /// Locale identifier for the SwiftUI `\.locale` environment override (drives date/number
    /// formatting and text-direction inference). `nil` for "System" → use the device locale.
    var localeIdentifier: String? { code }
}

@MainActor
@Observable
final class ThemeManager {
    var mode: ThemeMode { didSet { persist() } }
    /// Reading-text size multiplier (0.8 … 1.4).
    var fontScale: Double { didSet { persist() } }
    /// Typeface for the synced reading text (System / Serif / OpenDyslexic).
    var readingFont: ReadingFont { didSet { persist() } }
    /// Interface language. Writing it (1) redirects the running app's string lookups to that
    /// language's catalog immediately (via `LanguageBundle`), (2) writes Apple's `AppleLanguages`
    /// override for the next cold launch / system formatters, and (3) bumps `languageToken` so the
    /// SwiftUI view tree re-renders and re-resolves every string. No relaunch required.
    var appLanguage: AppLanguage { didSet { applyLanguage(); persist() } }

    /// Bumped on every language change. `RootView` keys its content `.id(...)` on this so the whole
    /// tab tree is rebuilt and every `Text`/`String(localized:)` re-resolves in the new language.
    private(set) var languageToken = 0

    init(_ mode: ThemeMode = .dark) {
        let d = UserDefaults.standard
        self.mode = ThemeMode(rawValue: d.string(forKey: "themeMode") ?? "") ?? mode
        let fs = d.double(forKey: "fontScale")
        self.fontScale = fs > 0 ? fs : 1.0
        self.readingFont = ReadingFont(rawValue: d.string(forKey: "readingFont") ?? "") ?? .system
        self.appLanguage = AppLanguage(rawValue: d.string(forKey: "appLanguage") ?? "") ?? .system
        // Install the bundle redirect at startup so the very first strings already resolve in the
        // persisted language (didSet does NOT fire from the initializer, so seed it explicitly).
        LanguageBundle.activate(language: appLanguage.code)
    }

    var colorScheme: ColorScheme { mode == .dark ? .dark : .light }
    func toggle() { mode = (mode == .dark) ? .light : .dark }

    static let fontSteps: [(String, Double)] = [("S", 0.85), ("M", 1.0), ("L", 1.18), ("XL", 1.38)]

    /// Apply the per-app language override live.
    /// 1. Redirect the running app's string lookups to the selected catalog (relaunch-free).
    /// 2. Write `AppleLanguages` (read by the system at launch + by `Locale`/formatters); `.system`
    ///    removes it so the device language wins.
    /// 3. Bump `languageToken` to force the SwiftUI tree to re-render in the new language.
    private func applyLanguage() {
        LanguageBundle.setLanguage(appLanguage.code)

        let d = UserDefaults.standard
        if let code = appLanguage.code {
            d.set([code], forKey: "AppleLanguages")
        } else {
            d.removeObject(forKey: "AppleLanguages")
        }

        languageToken &+= 1
    }

    private func persist() {
        UserDefaults.standard.set(mode.rawValue, forKey: "themeMode")
        UserDefaults.standard.set(fontScale, forKey: "fontScale")
        UserDefaults.standard.set(readingFont.rawValue, forKey: "readingFont")
        UserDefaults.standard.set(appLanguage.rawValue, forKey: "appLanguage")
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
    // Clamp to a finite, in-range value BEFORE the Int conversion: a non-finite input is treated
    // as 0, and an absurdly large value (e.g. a corrupt sync/manifest `duration`/`end` that flows
    // into a chapter/bookmark row) is capped — `Int(_:)` traps when the Double is outside Int's
    // range, so the ceiling keeps a bad package from crashing the chapter list / bookmark sheet.
    let safe = max(0, seconds.isFinite ? seconds : 0)
    let total = Int(min(safe, Double(Int32.max)))   // Int32.max secs ≈ 68 years — beyond any real book
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

/// Read a `key=value` launch argument (used for deterministic screenshots).
func launchArg(_ key: String) -> String? {
    ProcessInfo.processInfo.arguments
        .first { $0.hasPrefix("\(key)=") }
        .map { String($0.dropFirst(key.count + 1)) }
}
