import SwiftUI

/// Localized VoiceOver name for an icon-only control, derived from its SF Symbol. Used as the
/// accessibility label when a control has no visible text label; the per-symbol fallbacks resolve
/// via `String(localized:)` so VoiceOver speaks the active UI language.
func a11yName(_ system: String) -> String {
    switch system {
    case "play.fill": return String(localized: "Play")
    case "pause.fill": return String(localized: "Pause")
    case let s where s.hasPrefix("gobackward"): return String(localized: "Skip back")
    case let s where s.hasPrefix("goforward"): return String(localized: "Skip forward")
    case "bookmark", "bookmark.fill", "bookmark.circle.fill": return String(localized: "Bookmark")
    case "backward.end.fill": return String(localized: "Previous bookmark")
    case "forward.end.fill": return String(localized: "Next bookmark")
    case "moon.zzz.fill": return String(localized: "Sleep timer")
    case "speedometer": return String(localized: "Playback speed")
    case "rectangle.expand.diagonal": return String(localized: "Focus mode")
    case "xmark": return String(localized: "Exit focus mode")
    case "chevron.left": return String(localized: "Previous chapter")
    case "chevron.right": return String(localized: "Next chapter")
    case "plus": return String(localized: "Increase")
    case "minus": return String(localized: "Decrease")
    case "trash": return String(localized: "Delete")
    default: return system
    }
}

// MARK: - Circular transport button

struct CircleButton: View {
    let system: String
    var size: CGFloat = 72
    var prominent = false
    var enabled = true
    let action: () -> Void
    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(CircleStyle(system: system, size: size, prominent: prominent))
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.35)
            .accessibilityLabel(a11yName(system))
    }
}

private struct CircleStyle: ButtonStyle {
    let system: String; let size: CGFloat; let prominent: Bool
    func makeBody(configuration: Configuration) -> some View {
        CircleContent(system: system, size: size, prominent: prominent, pressed: configuration.isPressed)
    }
    struct CircleContent: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let system: String; let size: CGFloat; let prominent: Bool; let pressed: Bool
        var body: some View {
            Image(systemName: system)
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(prominent ? AnyShapeStyle(Brand.onAccent) : AnyShapeStyle(.primary))
                .frame(width: size, height: size)
                .background(prominent ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(scheme.controlFill),
                            in: .circle)
                .overlay(Circle().strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
                .scaleEffect(pressed ? 1.05 : (focused ? 1.13 : 1))
                .shadow(color: (prominent ? Brand.accent : .black).opacity(focused ? 0.55 : 0.18),
                        radius: focused ? 26 : 8, y: 6)
                .animation(Layout.focusSpring, value: focused)
                .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}

// MARK: - Glass pill button (icon + optional label), optional active tint

struct IconGlassButton: View {
    let system: String
    /// Localizable display label. A bare string literal at the call site is inferred as a
    /// `LocalizedStringKey`, so it resolves through the catalog (e.g. "Focus", "Delete").
    var label: LocalizedStringKey? = nil
    var active = false
    var dimLabel = false        // dim the label until focused (e.g. sleep countdown)
    var enabled = true          // when false: dim + non-focusable, so it reads as unavailable
    var iconTint: Color? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(PillStyle(system: system, label: label, active: active,
                                   dimLabel: dimLabel, iconTint: iconTint))
            // Match CircleButton's disabled treatment: glass pills don't dim on their own when
            // disabled, so gray them out explicitly (e.g. the next-chapter chevron at the end).
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.35)
            // A visible label localizes through the catalog directly; an icon-only pill falls back
            // to the symbol-derived localized name.
            .accessibilityLabel(label ?? LocalizedStringKey(a11yName(system)))
    }
}

private struct PillStyle: ButtonStyle {
    let system: String; let label: LocalizedStringKey?; let active: Bool; let dimLabel: Bool; let iconTint: Color?
    func makeBody(configuration: Configuration) -> some View {
        PillContent(system: system, label: label, active: active, dimLabel: dimLabel,
                    iconTint: iconTint, pressed: configuration.isPressed)
    }
    struct PillContent: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let system: String; let label: LocalizedStringKey?; let active: Bool
        let dimLabel: Bool; let iconTint: Color?; let pressed: Bool
        private var fg: AnyShapeStyle { active ? AnyShapeStyle(Brand.onAccent) : AnyShapeStyle(.primary) }
        private var showsLabel: Bool { label != nil && !(dimLabel && !focused) }
        var body: some View {
            HStack(spacing: 10) {
                Image(systemName: system).font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(iconTint.map(AnyShapeStyle.init) ?? fg)
                if let label, !(dimLabel && !focused) {     // fully hidden until focused
                    Text(label).font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(fg)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: focused)
            .padding(.horizontal, showsLabel ? 24 : 20)
            .frame(height: 64)
            .frame(minWidth: 64)
            .background(active ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(scheme.controlFill),
                        in: .capsule)
            .overlay(Capsule().strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
            .scaleEffect(pressed ? 1.04 : (focused ? 1.1 : 1))
            .shadow(color: .black.opacity(focused ? 0.4 : 0), radius: focused ? 20 : 0, y: 6)
            .animation(Layout.focusSpring, value: focused)
            .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}
