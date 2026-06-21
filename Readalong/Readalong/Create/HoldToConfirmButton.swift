import SwiftUI

// MARK: - Press-and-hold-to-confirm button (task 1)

/// A deliberate **press-and-hold** control for actions that spend money (generating a chapter). On a
/// Siri Remote, clicking-and-holding gives **instant** feedback — the label flips to a "Hold to …"
/// state and a gradient (`Brand.accent` → `Brand.accent2`) fills left→right over `holdDuration`
/// (~1.2s). Completing the hold fires `action`; releasing early cancels and the fill rewinds. This
/// replaces the old single-click Generate (which had "no instant feedback when you click"): the fill
/// responds the moment the button is held down, and the spend only happens once the hold completes.
///
/// tvOS specifics:
///   * `onLongPressGesture(…onPressingChanged:)` / `maximumDistance` gestures are **unavailable on
///     tvOS**, so we detect the press from the focused `Button`'s own `isPressed` instead — on the
///     Siri Remote, clicking-and-holding the touch surface keeps `configuration.isPressed == true`
///     for the hold, which the `ButtonStyle` exposes. We watch its rising/falling edge.
///   * The whole control is one focusable `Button` (the focus engine scrolls it on screen). Its
///     `action` is empty — a plain quick click must NOT spend; only a completed hold fires `action`.
///   * Press-DOWN starts the gradient fill animating to full + schedules the action for
///     `holdDuration` later; press-UP before then cancels and rewinds. A genuine quick click
///     (down→up faster than the hold) just cancels — no spend — which is the intended safety.
///   * Disabled state dims + drops focusability (matches `IconGlassButton`), so it reads as
///     unavailable while another chapter is generating.
struct HoldToConfirmButton: View {
    /// The idle label, e.g. "Press and hold to generate Chapter 2".
    let title: String
    /// A secondary line, e.g. the cost: "≈ $0.34 · ≈ 30 sec". Optional.
    var subtitle: String? = nil
    /// SF Symbol shown at the leading edge (idle). Defaults to a waveform (generation).
    var systemImage: String = "waveform"
    /// Whether the button can be held at all (false → dimmed, non-focusable).
    var enabled: Bool = true
    /// How long the user must hold to confirm. ~1.2s reads as deliberate without being tedious.
    var holdDuration: Double = 1.2
    /// Fired once a full hold completes.
    let action: () -> Void

    var body: some View {
        Button {
            // Intentionally empty — a plain click must NOT spend. The hold (tracked via isPressed in
            // the style) is the only path that fires `action`, after the full hold completes.
        } label: { Color.clear }
            .buttonStyle(HoldStyle(title: title, subtitle: subtitle, systemImage: systemImage,
                                   holdDuration: holdDuration, enabled: enabled, action: action))
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.4)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityHint(Text("Press and hold to confirm"))
            .accessibilityAddTraits(.isButton)
    }
}

/// The visual + hold logic for `HoldToConfirmButton`: a glass capsule with the accent focus border,
/// an idle label + optional subtitle, and a left→right gradient fill that grows during the hold. The
/// hold is driven off the button's own `isPressed` (the only press signal available on tvOS), watched
/// via `onChange` so press-down starts the fill+timer and press-up cancels.
private struct HoldStyle: ButtonStyle {
    let title: String
    let subtitle: String?
    let systemImage: String
    let holdDuration: Double
    let enabled: Bool
    let action: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        Content(title: title, subtitle: subtitle, systemImage: systemImage,
                holdDuration: holdDuration, enabled: enabled, action: action,
                pressed: configuration.isPressed)
    }

    private struct Content: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        let title: String
        let subtitle: String?
        let systemImage: String
        let holdDuration: Double
        let enabled: Bool
        let action: () -> Void
        /// The button's live pressed state (Siri Remote click held down). The single source of truth
        /// for whether the user is holding.
        let pressed: Bool

        /// 0…1 gradient fill fraction — animates to 1 over `holdDuration` on press-down, rewinds on
        /// release/cancel.
        @State private var fill: CGFloat = 0
        /// True between press-down and release — flips the label to the "Hold to …" copy.
        @State private var holding = false
        /// The pending "hold completed" work item; cancelled if the user releases early.
        @State private var completion: DispatchWorkItem?

        /// While holding, swap to the "Hold to …" prompt; the idle copy is the caller's `title`.
        private var displayTitle: String {
            holding ? "Hold to create… keep holding" : title
        }

        var body: some View {
            ZStack(alignment: .leading) {
                // The gradient fill — a capsule clipped to `fill` of the width. GeometryReader so the
                // fill is a real fraction of the button's width regardless of TV size.
                GeometryReader { geo in
                    Capsule()
                        .fill(LinearGradient(colors: [Brand.accent, Brand.accent2],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(0, geo.size.width * fill))
                }
                .allowsHitTesting(false)

                HStack(spacing: 14) {
                    Image(systemName: holding ? "hand.tap.fill" : systemImage)
                        .font(.system(size: 26, weight: .semibold))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: displayTitle)
                            .font(.system(size: 24, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.7)
                        if let subtitle, !subtitle.isEmpty {
                            Text(verbatim: subtitle)
                                .font(.system(size: 18, weight: .medium))
                                .lineLimit(1).opacity(0.85)
                        }
                    }
                    Spacer(minLength: 12)
                }
                .padding(.horizontal, 26)
                // Once the fill passes under the text, the dark on-accent color keeps it legible;
                // the idle (unfilled) state uses primary.
                .foregroundStyle(fill > 0.5 ? AnyShapeStyle(Brand.onAccent) : AnyShapeStyle(.primary))
            }
            .frame(maxWidth: .infinity, minHeight: 76)
            .background(scheme.controlFill, in: .capsule)
            .clipShape(.capsule)
            .overlay(Capsule().strokeBorder(Brand.accent.opacity(focused ? 1 : 0), lineWidth: 4))
            .scaleEffect(focused ? 1.04 : 1)
            .shadow(color: .black.opacity(focused ? 0.35 : 0), radius: focused ? 20 : 0, y: 6)
            .animation(Layout.focusSpring, value: focused)
            // Drive the hold off the button's pressed edge — the only press signal on tvOS.
            // VERIFY ON DEVICE: that the Siri Remote keeps `isPressed == true` for the full physical
            // click-and-hold (so the fill completes), and that a quick tap (down→up) cancels without
            // spending. The press edge is the same signal `PillStyle`/`RowStyle` use for their pressed
            // scale, so it's correct by construction, but the hold *timing* is hardware-dependent.
            .onChange(of: pressed) { _, isPressed in
                if isPressed { beginHold() } else { endHold() }
            }
            // Safety: if focus leaves mid-hold (e.g. the remote moves away), treat it as a release so
            // a half-fill never lingers or fires.
            .onChange(of: focused) { _, isFocused in
                if !isFocused { endHold() }
            }
        }

        /// Press-down: instant visual response — start the gradient fill animating to full and
        /// schedule the action to fire when the hold completes.
        private func beginHold() {
            guard enabled else { return }
            completion?.cancel()
            holding = true
            withAnimation(.linear(duration: holdDuration)) { fill = 1 }
            let work = DispatchWorkItem { fireCompleted() }
            completion = work
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDuration, execute: work)
        }

        /// Release: cancel the pending action (if it hasn't fired) and rewind the fill.
        private func endHold() {
            completion?.cancel()
            completion = nil
            if holding {
                holding = false
                withAnimation(.easeOut(duration: 0.18)) { fill = 0 }
            }
        }

        /// The hold completed: fire the action, then reset for a possible next hold.
        private func fireCompleted() {
            // Guard the cancel-vs-fire race: `DispatchWorkItem.cancel()` is a no-op once the item has
            // begun executing, so a release that lands microseconds before this fires would leave the
            // item to run anyway and spend after the user let go. `endHold` clears `holding` (and the
            // focus-loss path does too), so if we're no longer holding, a release/cancel beat us here —
            // honor it and do NOT fire `action` (the documented "release early cancels" contract).
            guard holding else { return }
            completion = nil
            holding = false
            action()
            fill = 0   // snap back; the action's own UI change covers the transition
        }
    }
}
