import SwiftUI

/// Human-readable accessibility label from an SF Symbol name (VoiceOver).
func a11yName(_ system: String, _ label: String?) -> String {
    if let label, !label.isEmpty { return label }
    switch system {
    case "play.fill": return "Play"
    case "pause.fill": return "Pause"
    case let s where s.hasPrefix("gobackward"): return "Skip back"
    case let s where s.hasPrefix("goforward"): return "Skip forward"
    case "bookmark", "bookmark.fill", "bookmark.circle.fill": return "Bookmark"
    case "backward.end.fill": return "Previous bookmark"
    case "forward.end.fill": return "Next bookmark"
    case "moon.zzz.fill": return "Sleep timer"
    case "speedometer": return "Playback speed"
    case "rectangle.expand.diagonal": return "Focus mode"
    case "xmark": return "Exit focus mode"
    case "chevron.left": return "Previous chapter"
    case "chevron.right": return "Next chapter"
    case "plus": return "Increase"
    case "minus": return "Decrease"
    case "trash": return "Delete"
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
            .accessibilityLabel(a11yName(system, nil))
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
    var label: String? = nil
    var active = false
    var dimLabel = false        // dim the label until focused (e.g. sleep countdown)
    var iconTint: Color? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) { Color.clear }
            .buttonStyle(PillStyle(system: system, label: label, active: active,
                                   dimLabel: dimLabel, iconTint: iconTint))
            .accessibilityLabel(a11yName(system, label))
    }
}

private struct PillStyle: ButtonStyle {
    let system: String; let label: String?; let active: Bool; let dimLabel: Bool; let iconTint: Color?
    func makeBody(configuration: Configuration) -> some View {
        PillContent(system: system, label: label, active: active, dimLabel: dimLabel,
                    iconTint: iconTint, pressed: configuration.isPressed)
    }
    struct PillContent: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let system: String; let label: String?; let active: Bool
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
