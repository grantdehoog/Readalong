import SwiftUI

/// Skip-interval chooser (press-and-hold a transport skip button). Offers 10/15/30/45/60s and
/// sets the live `c.skipBack` / `c.skipForward` (which drive both the button glyph and the
/// system remote's skip interval). One view serves both directions via `forward`. Presented as
/// a compact `.sheet`, matching the app's other sheets: `BackgroundBlooms`, Back-to-dismiss.
struct SkipIntervalPicker: View {
    @Environment(AudioController.self) private var c
    @Environment(\.dismiss) private var dismiss
    /// Which control opened the chooser — `true` = skip-forward, `false` = skip-back.
    let forward: Bool

    private var current: Double { forward ? c.skipForward : c.skipBack }
    private func apply(_ seconds: Double) {
        if forward { c.setSkipForward(seconds) } else { c.setSkipBack(seconds) }
        dismiss()
    }

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(spacing: 26) {
                header
                VStack(spacing: 14) {
                    ForEach(c.skipIntervals, id: \.self) { secs in
                        IntervalRow(seconds: secs, forward: forward,
                                    selected: Int(secs) == Int(current)) { apply(secs) }
                    }
                }
                .frame(maxWidth: 440)
                .focusSection()
            }
            .padding(.horizontal, Layout.edgeH).padding(.top, 50).padding(.bottom, 60)
        }
        .onExitCommand { dismiss() }
    }

    private var header: some View {
        VStack(spacing: 6) {
            Text(forward ? "Skip Forward" : "Skip Back")
                .font(.system(size: 48, weight: .bold)).foregroundStyle(.primary)
            Text("\(Int(current)) seconds")
                .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(Brand.accent)
        }
    }
}

// MARK: - Row

private struct IntervalRow: View {
    let seconds: Double
    let forward: Bool
    let selected: Bool
    let onPick: () -> Void

    var body: some View {
        Button(action: onPick) { Color.clear }
            .buttonStyle(IntervalRowStyle(seconds: seconds, forward: forward, selected: selected))
            .accessibilityLabel("\(Int(seconds)) seconds")
    }
}

private struct IntervalRowStyle: ButtonStyle {
    let seconds: Double
    let forward: Bool
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        Content(seconds: seconds, forward: forward, selected: selected, pressed: configuration.isPressed)
    }
    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let seconds: Double
        let forward: Bool
        let selected: Bool
        let pressed: Bool
        var body: some View {
            HStack(spacing: 16) {
                // Mirror the transport glyphs (gobackward.N / goforward.N) for the offered values,
                // falling back to the base symbol for any value without a numbered SF Symbol.
                Image(systemName: skipGlyph(forward ? "goforward" : "gobackward", seconds))
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(selected ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
                Text("\(Int(seconds))s")
                    .font(.system(size: 28, weight: selected ? .bold : .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(selected ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 24, weight: .bold)).foregroundStyle(Brand.accent)
                }
            }
            .padding(.horizontal, 28).frame(height: 64)
            .frame(maxWidth: .infinity)
            .background(scheme.controlFill, in: .capsule)
            .overlay(Capsule().strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
            .scaleEffect(pressed ? 0.99 : (focused ? 1.04 : 1))
            .animation(Layout.focusSpring, value: focused)
            .animation(.easeOut(duration: 0.12), value: pressed)
        }
    }
}
