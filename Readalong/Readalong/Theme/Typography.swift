import SwiftUI

// MARK: - Reading typeface resolution

/// Resolve a `ReadingFont` choice into a concrete `Font` at the given size/weight.
///
/// `.system` and `.serif` lean on the system face (so they always render and respect
/// Dynamic Type metrics). `.openDyslexic` maps to the bundled OpenDyslexic PostScript
/// names — there are only two faces (Regular / Bold), so any weight at semibold or above
/// uses the Bold cut and everything lighter uses Regular. `Font.custom` degrades
/// gracefully on its own: if the OpenDyslexic file is ever missing from the bundle it
/// falls back to the system font at the same size rather than crashing, so the picker is
/// safe even before the fonts are dropped in.
func readingFont(_ family: ReadingFont, size: CGFloat, weight: Font.Weight) -> Font {
    switch family {
    case .system:
        return .system(size: size, weight: weight)
    case .serif:
        return .system(size: size, weight: weight, design: .serif)
    case .openDyslexic:
        // OpenDyslexic ships only Regular + Bold; pick by weight bucket. `Font.Weight`
        // isn't `Comparable`, so match the heavy weights explicitly (semibold and up).
        let psName = isBoldish(weight) ? "OpenDyslexic-Bold" : "OpenDyslexic-Regular"
        return .custom(psName, size: size)
    }
}

/// Whether a SwiftUI weight should map to the Bold OpenDyslexic cut.
private func isBoldish(_ weight: Font.Weight) -> Bool {
    switch weight {
    case .semibold, .bold, .heavy, .black: return true
    default: return false
    }
}
