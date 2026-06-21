import SwiftUI

/// Focusable elements of the Now Reading screen. Owned by `ReaderView` so it can
/// move focus between the reading text and the transport (e.g. swipe up into text).
enum ReaderControl: Hashable {
    case text, expand, bookmark, bookmarkList, prevMark, nextMark, back, play, forward, sleep, speed, prevChapter, chapter, nextChapter
}

/// SF Symbols only ship numbered skip glyphs (`gobackward.N` / `goforward.N`) for a fixed set of
/// values. A stored interval outside that set (e.g. a legacy 20s, or a future preset change) would
/// resolve to a NON-EXISTENT symbol and render as a BLANK button. Use the numbered glyph only for
/// the supported values and fall back to the un-numbered base symbol otherwise, so the control is
/// never empty. `base` is "gobackward" or "goforward".
private let skipGlyphSeconds: Set<Int> = [5, 10, 15, 30, 45, 60, 75, 90]
func skipGlyph(_ base: String, _ seconds: Double) -> String {
    let n = Int(seconds)
    return skipGlyphSeconds.contains(n) ? "\(base).\(n)" : base
}

struct TransportBar: View {
    @Environment(AudioController.self) private var c
    @FocusState.Binding var focus: ReaderControl?
    @State private var sleepIndex = 0
    @State private var showBookmarks = false
    @State private var showSpeedPicker = false           // press-and-hold on the speed pill
    @State private var showSkipBackPicker = false        // press-and-hold on skip-back
    @State private var showSkipForwardPicker = false     // press-and-hold on skip-forward

    let onExpand: () -> Void

    /// Sleep control cycle: off → minute timers → "End of chapter" → back to off. The minute
    /// timers set an absolute `sleepAt`; the last step arms the chapter-end pause (Task A).
    private enum SleepStep: Equatable {
        case off
        case minutes(Int)
        case endOfChapter
    }
    private let sleepSteps: [SleepStep] =
        [.off, .minutes(5), .minutes(10), .minutes(15), .minutes(30), .minutes(45), .minutes(60), .endOfChapter]

    var body: some View {
        VStack(spacing: 16) {
            scrubber
            controls
        }
        .padding(.horizontal, 40)
        .padding(.vertical, 18)
        .glassEffect(.regular, in: .rect(cornerRadius: 32))
        // Warn when output is muted (e.g. AirPods/Bluetooth at zero) so silence isn't a mystery.
        .overlay(alignment: .top) {
            if c.isVolumeOff { volumeOffPill.offset(y: -56) }
        }
        .sheet(isPresented: $showBookmarks) { BookmarksView() }
        .sheet(isPresented: $showSpeedPicker) { SpeedPickerView() }
        .sheet(isPresented: $showSkipBackPicker) { SkipIntervalPicker(forward: false) }
        .sheet(isPresented: $showSkipForwardPicker) { SkipIntervalPicker(forward: true) }
        .onAppear { if launchArg("immersive") != "1", focus == nil { focus = .play } }
    }

    private var volumeOffPill: some View {
        Label("Volume is off", systemImage: "speaker.slash.fill")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(Color(hex: 0xFF8A8A))
            .padding(.horizontal, 22).padding(.vertical, 11)
            .glassEffect(.regular, in: .capsule)
            .transition(.opacity)
            .accessibilityLabel("No audio — volume is off")
    }

    private var scrubber: some View {
        HStack(spacing: 22) {
            Text(formatTime(c.currentTime))
                .font(.system(size: 23, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary).monospacedDigit().frame(width: 88, alignment: .leading)
            ScrubTrack(progress: c.progress, marks: c.bookmarkFractions)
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
                // Tap skips; press-and-hold (Siri Remote click-and-hold) opens the interval chooser.
                // `highPriorityGesture(LongPressGesture)` is the reliable tvOS idiom: a quick Select
                // never satisfies the long press so it falls through to the button's skip action,
                // while a held click fires the chooser. (Plain `.onLongPressGesture` can swallow the
                // short Select on a focusable Button.)
                CircleButton(system: skipGlyph("gobackward", c.skipBack)) { c.seekBackward() }
                    .focused($focus, equals: .back)
                    .highPriorityGesture(LongPressGesture(minimumDuration: 0.4)
                        .onEnded { _ in showSkipBackPicker = true })
                CircleButton(system: c.isPlaying ? "pause.fill" : "play.fill", size: 78, prominent: true) {
                    c.toggle()
                }.focused($focus, equals: .play)
                CircleButton(system: skipGlyph("goforward", c.skipForward)) { c.seekForward() }
                    .focused($focus, equals: .forward)
                    .highPriorityGesture(LongPressGesture(minimumDuration: 0.4)
                        .onEnded { _ in showSkipForwardPicker = true })
            }

            HStack(spacing: 0) {
                HStack(spacing: 16) {
                    IconGlassButton(system: "rectangle.expand.diagonal", label: "Focus") { onExpand() }
                        .focused($focus, equals: .expand)
                    // The bookmark toggle sits in the MIDDLE; the prev/next-bookmark arrows flank it
                    // and only appear once at least one bookmark exists. Tap the toggle to add/remove
                    // a bookmark here; press-and-hold it to open the full bookmarks list (this
                    // replaces the old separate list button — the menu now lives in the bookmark).
                    if c.hasBookmarks {
                        // Grayed out (like the chapter chevrons) when there's no earlier bookmark to jump to.
                        IconGlassButton(system: "backward.end.fill", enabled: c.hasPrevBookmark) { c.prevBookmark() }
                            .focused($focus, equals: .prevMark)
                    }
                    IconGlassButton(system: c.isBookmarkedHere ? "bookmark.fill" : "bookmark",
                                    iconTint: c.isBookmarkedHere ? Brand.accent : nil) { c.toggleBookmark() }
                        .focused($focus, equals: .bookmark)
                        .highPriorityGesture(LongPressGesture(minimumDuration: 0.4)
                            .onEnded { _ in if c.hasBookmarks { showBookmarks = true } })
                    if c.hasBookmarks {
                        // Grayed out when there's no later bookmark to skip to (no wrap-around).
                        IconGlassButton(system: "forward.end.fill", enabled: c.hasNextBookmark) { c.nextBookmark() }
                            .focused($focus, equals: .nextMark)
                    }
                }
                Spacer(minLength: 24)
                HStack(spacing: 16) {
                    IconGlassButton(system: sleepIcon, label: sleepLabel,
                                    dimLabel: true,
                                    iconTint: c.isSleepArmed ? Brand.accent : nil) { cycleSleep() }
                        .focused($focus, equals: .sleep)
                    // Tap cycles presets; press-and-hold opens the granular (0.05-step) picker.
                    // The rate is dynamic data (e.g. "1.5×") — interpolated so it renders verbatim.
                    IconGlassButton(system: "speedometer",
                                    label: "\(String(format: "%g×", Double(c.rate)))") { c.cycleSpeed() }
                        .focused($focus, equals: .speed)
                        .highPriorityGesture(LongPressGesture(minimumDuration: 0.4)
                            .onEnded { _ in showSpeedPicker = true })
                }
            }
        }
    }

    // Label tells the mode apart: the live countdown for a minute timer, "Chapter" when armed
    // to stop at the chapter end, and "Sleep" when off. (Hidden until focused via `dimLabel`.)
    // "Chapter"/"Sleep" are static keys that localize; the countdown is dynamic time (no lookup).
    private var sleepLabel: LocalizedStringKey {
        if c.sleepIsEndOfChapter { return "Chapter" }
        if let r = c.sleepRemaining { return "\(formatTime(r))" }
        return "Sleep"
    }

    // Distinct glyph for the end-of-chapter mode so it's recognizable at a glance even before
    // the label reveals on focus.
    private var sleepIcon: String {
        c.sleepIsEndOfChapter ? "moon.stars.fill" : "moon.zzz.fill"
    }

    /// Advance to the next sleep step (off → minute timers → end-of-chapter → off), applying it
    /// to the controller. Kept in sync with the controller so the label always reflects reality.
    ///
    /// The controller clears sleep on its own when a minute timer expires or an end-of-chapter
    /// pause fires (both are one-shot). If that happened since our last press, our local cycle
    /// position is stale — so when the controller reports nothing armed, snap back to "off"
    /// first. That way the next press always resumes the cycle at the first timer instead of
    /// skipping ahead (or re-confirming "off") from a phantom position.
    private func cycleSleep() {
        if !c.isSleepArmed { sleepIndex = 0 }
        sleepIndex = (sleepIndex + 1) % sleepSteps.count
        switch sleepSteps[sleepIndex] {
        case .off:           c.clearSleep()
        case .minutes(let m): c.setSleep(minutes: m)
        case .endOfChapter:  c.setSleepEndOfChapter()
        }
    }
}

// MARK: - Scrub progress track (seek via skip buttons)

struct ScrubTrack: View {
    @Environment(\.colorScheme) private var scheme
    let progress: Double
    var marks: [Double] = []        // bookmark positions (0…1) in the current chapter
    var body: some View {
        GeometryReader { geo in
            let w = max(10, geo.size.width * progress)
            ZStack(alignment: .leading) {
                Capsule().fill(scheme.trackFill).frame(height: 8)
                Capsule().fill(Brand.accent).frame(width: w, height: 8)
                // Bookmark ticks sit above the track but below the thumb.
                ForEach(Array(marks.enumerated()), id: \.offset) { _, m in
                    Capsule().fill(Brand.accent2)
                        .frame(width: 4, height: 18)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .offset(x: min(geo.size.width - 4, max(0, geo.size.width * m - 2)))
                }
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
