import XCTest
import SwiftUI
@testable import Readalong

/// Pass-2 deep bug-hunt tests for the PURE Settings / theme / localization logic the Settings and
/// bookmark views drive. View bodies aren't unit-testable, but the value logic behind the rows is:
///   • `ThemeManager` UserDefaults round-trips (mode / fontScale / readingFont / appLanguage),
///     including the invalid-stored-value fallbacks the init relies on.
///   • `AppLanguage` / `ReadingFont` / `ThemeMode` label + code mappings that drive the SelectRows.
///   • `LanguageBundle.setLanguage` normalization ("System"/empty → nil; a real code sticks).
///   • `ThemeManager.fontSteps` integrity (the "Reading size" SelectRow options + the `closest`
///     match the row uses must all be positive, ascending, and contain the 1.0 default).
///
/// `ThemeManager` persists into `UserDefaults.standard` (its keys aren't redirectable), so every
/// test snapshots and restores exactly the keys it can touch — nothing leaks into real defaults, and
/// no keychain is involved (safe for the unsigned tvOS test host).
@MainActor
final class Audit2_SettingsBookmarksTests: XCTestCase {

    private let keys = ["themeMode", "fontScale", "readingFont", "appLanguage", "AppleLanguages"]
    private var saved: [String: Any?] = [:]
    private var savedLanguage: String?

    override func setUp() {
        super.setUp()
        let d = UserDefaults.standard
        saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, d.object(forKey: $0)) })
        savedLanguage = LanguageBundle.selected
        for k in keys { d.removeObject(forKey: k) }
    }

    override func tearDown() {
        let d = UserDefaults.standard
        for (k, v) in saved {
            if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) }
        }
        LanguageBundle.setLanguage(savedLanguage)
        super.tearDown()
    }

    // MARK: - ThemeManager round-trips

    func testThemeManagerDefaultsWhenNothingPersisted() {
        let tm = ThemeManager()                 // clean defaults (cleared in setUp)
        XCTAssertEqual(tm.mode, .dark)
        XCTAssertEqual(tm.fontScale, 1.0)
        XCTAssertEqual(tm.readingFont, .system)
        XCTAssertEqual(tm.appLanguage, .system)
        XCTAssertEqual(tm.colorScheme, .dark)
    }

    func testThemeManagerPersistsAndReloadsMode() {
        let a = ThemeManager()
        a.mode = .light
        XCTAssertEqual(a.colorScheme, .light)
        // A fresh manager must read the persisted choice back.
        XCTAssertEqual(ThemeManager().mode, .light)
    }

    func testThemeManagerToggleFlipsMode() {
        let tm = ThemeManager()
        let start = tm.mode
        tm.toggle()
        XCTAssertNotEqual(tm.mode, start)
        tm.toggle()
        XCTAssertEqual(tm.mode, start)
    }

    func testThemeManagerPersistsFontScaleAndFont() {
        let a = ThemeManager()
        a.fontScale = 1.18
        a.readingFont = .openDyslexic
        let b = ThemeManager()
        XCTAssertEqual(b.fontScale, 1.18, accuracy: 0.0001)
        XCTAssertEqual(b.readingFont, .openDyslexic)
    }

    func testThemeManagerInvalidStoredValuesFallBack() {
        let d = UserDefaults.standard
        d.set("not-a-mode", forKey: "themeMode")
        d.set("not-a-font", forKey: "readingFont")
        d.set("not-a-language", forKey: "appLanguage")
        d.set(0.0, forKey: "fontScale")             // 0 must fall back to 1.0 (init guards fs > 0)
        let tm = ThemeManager()
        XCTAssertEqual(tm.mode, .dark)
        XCTAssertEqual(tm.readingFont, .system)
        XCTAssertEqual(tm.appLanguage, .system)
        XCTAssertEqual(tm.fontScale, 1.0)
    }

    func testThemeManagerLanguageWritesAndClearsAppleLanguages() {
        let d = UserDefaults.standard
        let tm = ThemeManager()
        tm.appLanguage = .es
        XCTAssertEqual(d.stringArray(forKey: "AppleLanguages")?.first, "es")
        // Selecting System clears the per-app OVERRIDE (removeObject), after which the key falls back
        // to the OS-provided device language — AppleLanguages always exists in the global domain, so it
        // is NOT nil. Assert the "es" override is gone rather than expecting nil.
        tm.appLanguage = .system
        XCTAssertNotEqual(d.stringArray(forKey: "AppleLanguages")?.first, "es",
                          "selecting System should clear the per-app language override")
    }

    func testThemeManagerLanguageChangeBumpsToken() {
        let tm = ThemeManager()
        let before = tm.languageToken
        tm.appLanguage = .fr
        XCTAssertEqual(tm.languageToken, before + 1)
        tm.appLanguage = .de
        XCTAssertEqual(tm.languageToken, before + 2)
    }

    // MARK: - fontSteps integrity (Reading size SelectRow)

    func testFontStepsArePositiveAscendingAndContainDefault() {
        let steps = ThemeManager.fontSteps
        XCTAssertFalse(steps.isEmpty)
        XCTAssertTrue(steps.allSatisfy { $0.1 > 0 }, "every reading-size multiplier must be > 0")
        let values = steps.map { $0.1 }
        XCTAssertEqual(values, values.sorted(), "steps must ascend so the picker reads S→XL")
        XCTAssertTrue(values.contains(1.0), "the 1.0 default must be a selectable step")
        // Labels must be unique (they're the row's display text).
        XCTAssertEqual(Set(steps.map { $0.0 }).count, steps.count)
    }

    /// Mirrors the `closest(_:)` logic SettingsView uses to map an arbitrary stored scale onto a
    /// step. Whatever the scale, the nearest step must be a real member of `fontSteps` — so the
    /// "Reading size" row always shows a value (never the em-dash fallback) for an in-app scale.
    func testClosestFontStepIsAlwaysAMemberForRealScales() {
        let steps = ThemeManager.fontSteps.map { $0.1 }
        func closest(_ v: Double) -> Double {
            ThemeManager.fontSteps.min { abs($0.1 - v) < abs($1.1 - v) }?.1 ?? 1.0
        }
        for v in [0.5, 0.85, 0.9, 1.0, 1.1, 1.18, 1.3, 1.38, 2.0] {
            XCTAssertTrue(steps.contains(closest(v)), "closest(\(v)) must land on a real step")
        }
        // Each step maps to itself (exact match wins).
        for s in steps { XCTAssertEqual(closest(s), s) }
    }

    // MARK: - Enum mappings driving the SelectRows

    func testAppLanguageCodeAndLocaleMapping() {
        XCTAssertNil(AppLanguage.system.code)
        XCTAssertNil(AppLanguage.system.localeIdentifier)
        XCTAssertEqual(AppLanguage.en.code, "en")
        XCTAssertEqual(AppLanguage.zhHans.code, "zh-Hans")
        XCTAssertEqual(AppLanguage.ptBR.code, "pt-BR")
        // localeIdentifier tracks code for every non-system case.
        for lang in AppLanguage.allCases where lang != .system {
            XCTAssertEqual(lang.localeIdentifier, lang.code)
            XCTAssertEqual(lang.code, lang.rawValue)
        }
    }

    func testAppLanguageIdentityAndLabelsUnique() {
        // `id == rawValue` (drives ForEach identity in the Language SelectRow); ids must be unique.
        XCTAssertEqual(AppLanguage.allCases.map(\.id), AppLanguage.allCases.map(\.rawValue))
        XCTAssertEqual(Set(AppLanguage.allCases.map(\.id)).count, AppLanguage.allCases.count)
        // No label should be empty (each is shown verbatim in the menu).
        XCTAssertTrue(AppLanguage.allCases.allSatisfy { !$0.label.isEmpty })
    }

    func testThemeModeAndReadingFontLabelsAndSymbols() {
        XCTAssertEqual(Set(ThemeMode.allCases.map(\.id)), ["dark", "light"])
        XCTAssertTrue(ThemeMode.allCases.allSatisfy { !$0.label.isEmpty && !$0.symbol.isEmpty })
        XCTAssertEqual(ThemeMode.dark.symbol, "moon.stars.fill")
        XCTAssertEqual(ThemeMode.light.symbol, "sun.max.fill")
        XCTAssertTrue(ReadingFont.allCases.allSatisfy { !$0.label.isEmpty })
        XCTAssertEqual(Set(ReadingFont.allCases.map(\.id)).count, ReadingFont.allCases.count)
    }

    // MARK: - LanguageBundle normalization

    func testLanguageBundleNormalizesSystemAndEmptyToNil() {
        LanguageBundle.setLanguage("es")
        XCTAssertEqual(LanguageBundle.selected, "es")
        LanguageBundle.setLanguage("")            // empty → System (nil), no redirect
        XCTAssertNil(LanguageBundle.selected)
        LanguageBundle.setLanguage("fr")
        XCTAssertEqual(LanguageBundle.selected, "fr")
        LanguageBundle.setLanguage(nil)           // explicit System
        XCTAssertNil(LanguageBundle.selected)
    }

    // MARK: - LegalDoc mapping (Legal SelectRow → sheet)

    func testLegalDocTitlesSubtitlesAndSectionsPopulated() {
        for doc in [LegalDoc.terms, LegalDoc.privacy] {
            XCTAssertFalse(doc.title.isEmpty)
            XCTAssertFalse(doc.subtitle.isEmpty)
            XCTAssertFalse(doc.sections.isEmpty)
            // Section ids are headings; the ForEach uses enumerated offsets, but headings should
            // still be non-empty for the real sections so the card renders a title.
            XCTAssertTrue(doc.sections.allSatisfy { !$0.heading.isEmpty && !$0.body.isEmpty })
        }
        XCTAssertEqual(LegalDoc.terms.id, "terms")
        XCTAssertEqual(LegalDoc.privacy.id, "privacy")
    }
}
