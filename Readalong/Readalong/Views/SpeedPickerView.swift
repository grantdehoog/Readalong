import SwiftUI

/// Granular speed picker (press-and-hold the transport speed pill). Covers the full fine
/// range `c.minRate…c.maxRate` in `c.rateStep` (0.05) increments — a focusable column of
/// values plus a −/+ fine stepper — and sets `c.setRate(_:)` live. (A normal tap on the pill
/// still quick-cycles the presets; this is the fine control.) Presented as a `.sheet`, matching
/// the app's other sheets: `BackgroundBlooms`, Back-to-dismiss, our own accent focus ring.
struct SpeedPickerView: View {
    @Environment(AudioController.self) private var c
    @Environment(\.dismiss) private var dismiss

    /// Every 0.05 step across the fine range, high→low so faster speeds sit at the top.
    private var values: [Float] {
        let n = Int(((c.maxRate - c.minRate) / c.rateStep).rounded())
        return (0...n).map { c.maxRate - Float($0) * c.rateStep }
    }

    /// Snap the live rate to the grid so exactly one row reads as selected.
    private func isSelected(_ v: Float) -> Bool { abs(v - c.rate) < c.rateStep / 2 }

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(spacing: 26) {
                header
                stepper
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 12) {
                            ForEach(values, id: \.self) { v in
                                SpeedRow(value: v, selected: isSelected(v)) {
                                    c.setRate(v); dismiss()
                                }
                                .id(gridKey(v))
                            }
                        }
                        .padding(.vertical, 10)
                        .frame(maxWidth: 440)
                        .frame(maxWidth: .infinity)
                    }
                    .focusSection()
                    // Open scrolled to the current speed so it's the natural starting focus.
                    .onAppear { proxy.scrollTo(gridKey(c.rate), anchor: .center) }
                }
            }
            .padding(.horizontal, Layout.edgeH).padding(.top, 50).padding(.bottom, 60)
        }
        .onExitCommand { dismiss() }
    }

    /// Stable id for a rate snapped to the 0.05 grid (avoids Float equality pitfalls in scrollTo).
    private func gridKey(_ v: Float) -> Int { Int((v / c.rateStep).rounded()) }

    private var header: some View {
        VStack(spacing: 6) {
            Text("Playback Speed").font(.system(size: 48, weight: .bold)).foregroundStyle(.primary)
            Text(String(format: "%g×", Double(c.rate)))
                .font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(Brand.accent)
        }
    }

    // −/+ fine stepper: nudge one 0.05 step at a time without leaving the picker.
    private var stepper: some View {
        HStack(spacing: 22) {
            IconGlassButton(system: "minus", enabled: c.rate > c.minRate + c.rateStep / 2) {
                c.nudgeRate(-1)
            }
            Text(String(format: "%g×", Double(c.rate)))
                .font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundStyle(.primary).frame(width: 140)
            IconGlassButton(system: "plus", enabled: c.rate < c.maxRate - c.rateStep / 2) {
                c.nudgeRate(1)
            }
        }
    }
}

// MARK: - Row

private struct SpeedRow: View {
    let value: Float
    let selected: Bool
    let onPick: () -> Void

    var body: some View {
        Button(action: onPick) { Color.clear }
            .buttonStyle(SpeedRowStyle(value: value, selected: selected))
            .accessibilityLabel(String(format: "%g times", Double(value)))
    }
}

private struct SpeedRowStyle: ButtonStyle {
    let value: Float
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        Content(value: value, selected: selected, pressed: configuration.isPressed)
    }
    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let value: Float
        let selected: Bool
        let pressed: Bool
        var body: some View {
            HStack {
                Text(String(format: "%g×", Double(value)))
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
