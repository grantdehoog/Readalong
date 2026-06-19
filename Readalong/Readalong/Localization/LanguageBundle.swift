import Foundation

/// Live, relaunch-free in-app language switching.
///
/// ## The problem
/// Writing `AppleLanguages` to `UserDefaults` (Apple's per-app language override) only takes
/// effect on the NEXT cold launch — the running process keeps resolving strings against the
/// bundle it picked at startup. So a `Text("Settings")` already on screen never re-localizes
/// when the user picks a new language, which is exactly the bug the user reported.
///
/// ## The fix (bundle redirection via swizzle)
/// Every `Text("key")`, `String(localized:)`, and `NSLocalizedString(...)` ultimately calls
/// `Bundle.main.localizedString(forKey:value:table:)`. We swap `Bundle.main`'s class for a
/// subclass (`LanguageBundle`) whose override of that method forwards the lookup to the
/// `.lproj` bundle for the *currently selected* language. Change the selection and the very
/// next lookup resolves in the new language — no relaunch.
///
/// Combined with a SwiftUI view-tree refresh (RootView re-renders on the language token and
/// re-runs every `Text`/`String(localized:)`), the whole app switches language immediately.
/// We still keep writing `AppleLanguages` so the *next* cold launch and the system formatters
/// (dates, numbers, `Locale.current`) follow the same choice.
///
/// "System" (`nil` language) clears the redirect, so lookups fall back to `Bundle.main`'s own
/// resolution = the device language.
enum LanguageBundle {
    /// The currently selected language code (e.g. "en", "es", "zh-Hans"), or `nil` for "System".
    /// Read by the swizzled lookup on every string resolution.
    private(set) static var selected: String?

    /// Install the swizzle exactly once. Safe to call repeatedly (guarded). Call at launch BEFORE
    /// the first string is resolved, and seed `selected` from the persisted choice.
    static func activate(language: String?) {
        installOnce()
        setLanguage(language)
    }

    /// Point the redirect at a new language (or `nil` to follow the system). Resolves the matching
    /// `.lproj` bundle once and caches it; the next string lookup uses it immediately.
    static func setLanguage(_ language: String?) {
        // Normalize "System"/empty to nil so we cleanly fall through to the base bundle.
        let lang = (language?.isEmpty == false) ? language : nil
        selected = lang
        cachedBundle = lang.flatMap { code in
            // Prefer an exact .lproj match; fall back to the language-only prefix (e.g. "pt" for
            // "pt-BR") so a regional code still finds its catalog if only the base is present.
            lprojBundle(for: code) ?? lprojBundle(for: String(code.prefix(while: { $0 != "-" })))
        }
    }

    /// The `.lproj` bundle currently driving lookups (nil ⇒ follow the device language).
    fileprivate static var cachedBundle: Bundle?

    private static func lprojBundle(for code: String) -> Bundle? {
        guard let path = Bundle.main.path(forResource: code, ofType: "lproj") else { return nil }
        return Bundle(path: path)
    }

    /// One-time `object_setClass` swap of `Bundle.main` to our subclass. Idempotent.
    private static var installed = false
    private static func installOnce() {
        guard !installed else { return }
        installed = true
        object_setClass(Bundle.main, LanguageBundleClass.self)
    }
}

/// The `Bundle.main` subclass installed by `LanguageBundle`. Its only job is to forward localized
/// string lookups to the selected language's `.lproj` bundle. When no language is selected (System),
/// it defers to the normal superclass behavior = device language.
private final class LanguageBundleClass: Bundle, @unchecked Sendable {
    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        if let redirect = LanguageBundle.cachedBundle {
            return redirect.localizedString(forKey: key, value: value, table: tableName)
        }
        return super.localizedString(forKey: key, value: value, table: tableName)
    }
}
