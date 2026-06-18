import SwiftUI

/// Focusable elements of the Now Reading screen. Owned by `ReaderView` so it can
/// move focus between the reading text and the transport (e.g. swipe up into text).
enum ReaderControl: Hashable {
    case text, expand, back, play, forward, sleep, speed, prevChapter, nextChapter
}

struct TransportBar: View {
    @Environment(AudioController.self) private var c
    @FocusState.Binding var focus: ReaderControl?
    @State private var sleepIndex = 0

    let onExpand: () -> Void

    private let sleepOptions: [Int?] = [nil, 5, 10, 15, 30, 45, 60]

    var body: some View {
        VStack(spacing: 16) {
            scrubber
            controls
        }
        .padding(.horizontal, 40)
        .padding(.vertical, 18)
        .glassEffect(.regular, in: .rect(cornerRadius: 32))
        .onAppear { if launchArg("immersive") != "1", focus == nil { focus = .play } }
    }

    private var scrubber: some View {
        HStack(spacing: 22) {
            Text(formatTime(c.currentTime))
                .font(.system(size: 23, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary).monospacedDigit().frame(width: 88, alignment: .leading)
            ScrubTrack(progress: c.progress)
            Text(formatTime(c.duration))
                .font(.system(size: 23, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary).monospacedDigit().frame(width: 88, alignment: .trailing)
        }
    }

    // The center playback cluster is centered in its own layer so it never shifts when
    // a side button changes width. The side clusters are pinned to the edges, so when the
    // sleep pill reveals its label on focus it grows inward without nudging anything else.
    private var controls: some View {
        ZStack {
            HStack(spacing: 26) {
                CircleButton(system: "gobackward.\(Int(c.skipBack))") { c.seekBackward() }
                    .focused($focus, equals: .back)
                CircleButton(system: c.isPlaying ? "pause.fill" : "play.fill", size: 78, prominent: true) {
                    c.toggle()
                }.focused($focus, equals: .play)
                CircleButton(system: "goforward.\(Int(c.skipForward))") { c.seekForward() }
                    .focused($focus, equals: .forward)
            }

            HStack(spacing: 0) {
                IconGlassButton(system: "rectangle.expand.diagonal", label: "Focus") { onExpand() }
                    .focused($focus, equals: .expand)
                Spacer(minLength: 24)
                HStack(spacing: 16) {
                    IconGlassButton(system: "moon.zzz.fill", label: sleepLabel,
                                    dimLabel: true,
                                    iconTint: c.sleepRemaining != nil ? Brand.accent : nil) { cycleSleep() }
                        .focused($focus, equals: .sleep)
                    IconGlassButton(system: "speedometer",
                                    label: String(format: "%g×", Double(c.rate))) { c.cycleSpeed() }
                        .focused($focus, equals: .speed)
                }
            }
        }
    }

    private var sleepLabel: String {
        if let r = c.sleepRemaining { return formatTime(r) }
        return "Sleep"
    }

    private func cycleSleep() {
        sleepIndex = (sleepIndex + 1) % sleepOptions.count
        c.setSleep(minutes: sleepOptions[sleepIndex])
    }
}

// MARK: - Scrub progress track (seek via skip buttons)

struct ScrubTrack: View {
    @Environment(\.colorScheme) private var scheme
    let progress: Double
    var body: some View {
        GeometryReader { geo in
            let w = max(10, geo.size.width * progress)
            ZStack(alignment: .leading) {
                Capsule().fill(scheme.trackFill).frame(height: 8)
                Capsule().fill(Brand.accent).frame(width: w, height: 8)
                Circle().fill(.white).frame(width: 20, height: 20)
                    .overlay(Circle().strokeBorder(Brand.accent.opacity(0.5), lineWidth: 1))
                    .shadow(color: .black.opacity(0.4), radius: 5, y: 2)
                    .offset(x: min(geo.size.width - 20, w - 10))
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 26)
    }
}
