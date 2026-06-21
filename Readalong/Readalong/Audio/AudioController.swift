import SwiftUI
import AVFoundation
import MediaPlayer
import Observation

@MainActor
@Observable
final class AudioController {
    private(set) var book: Book?
    private(set) var chapterIndex = 0
    var currentTime: Double = 0
    var isPlaying = false
    var rate: Float = 1.0
    var skipBack: Double = 15
    var skipForward: Double = 30
    var sleepAt: Date?
    /// "Sleep at end of chapter" mode: when set, the current chapter does NOT auto-advance —
    /// playback pauses when it finishes and the flag clears (a one-shot sleep). Mutually
    /// exclusive with the minute-based `sleepAt` timer; setting either clears the other.
    private(set) var sleepAtChapterEnd = false

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var virtual = false
    private var lastTick: Date?
    private var lastSave = Date.distantPast
    /// URL currently loaded into `player` — lets a shared combined-audio book reuse
    /// one player across chapters instead of reloading the file each time.
    private var loadedURL: URL?
    /// True when every chapter points at the same audio file (v2 packages): we then
    /// play one file and seek/clamp to each chapter's `audioStart` window.
    private var sharedAudio = false

    /// How long the synthetic chapter-intro line is held before the spoken audio starts.
    /// Kept short (latency fix): the hold only ever runs on AUTO-advance between chapters,
    /// never on an explicit play press, and any transport input cancels it immediately.
    let introDuration: Double = 0.8
    /// True while the chapter-intro line is showing and audio is paused at the chapter
    /// start. Drives the highlight/caret on the synthetic intro line (see `activeIndex`).
    private(set) var introActive = false
    private var introTimer: Timer?
    /// Real display segments for the current chapter (intro line excluded). `lines`
    /// shows these re-indexed after the intro; all timing/seeking uses these times.
    private var audioSegments: [SyncSegment] = []

    private var remoteCommandsRegistered = false

    /// Whether playback was active when an audio-session interruption BEGAN. The system only
    /// permits resuming an interruption it paused; resuming one that hit us while already paused
    /// would start audio the user had stopped. Remembered on `.began`, consulted on `.ended`.
    private var wasPlayingBeforeInterruption = false

    /// Bookmarks for the current book (sorted), loaded on `load`; toggling persists via BookmarkStore.
    private(set) var bookmarks: [BookmarkStore.Bookmark] = []

    /// System output volume (0…1), observed so we can warn when it's muted. On tvOS this
    /// reflects AirPods/Bluetooth output; HDMI/TV volume is the TV's own domain (reads full).
    private(set) var outputVolume: Float = 1
    private var volumeObservation: NSKeyValueObservation?
    /// True when output is effectively silenced (or forced via the `volumeoff=1` screenshot hook).
    var isVolumeOff: Bool { outputVolume <= 0.0001 || launchArg("volumeoff") == "1" }

    /// Quick-cycle presets for the transport speed pill.
    let speeds: [Float] = [0.5, 0.75, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0]
    /// Continuous range + grid for fine ("custom") speed editing in Settings.
    let minRate: Float = 0.5
    let maxRate: Float = 3.0
    let rateStep: Float = 0.05

    /// True once the shared `AVAudioSession` has been configured + activated. Latency fix:
    /// we activate the session ONCE up front (and keep it active) instead of re-activating on
    /// every chapter load, so the first `play()` of a session doesn't stall on session setup.
    /// Set optimistically when activation is *dispatched* (off-main) so we never schedule it twice.
    private var sessionActivated = false

    /// Serial background queue for `AVAudioSession` activation. Apple warns that activating the
    /// session on the main thread "can lead to UI unresponsiveness"; the user saw the screen freeze
    /// when auditioning a voice. `AVAudioSession` is thread-safe, so we hop the (potentially
    /// blocking) `setActive`/category calls here while the player itself stays on the main actor.
    private let sessionQueue = DispatchQueue(label: "com.readalong.audiosession")

    init() {
        // Restore the user's saved playback preferences (speed + skip intervals) so the choices
        // made via the transport's long-press pickers / Settings persist across launches. Clamp the
        // rate to the allowed range in case an out-of-range value was ever written.
        rate = min(maxRate, max(minRate, PlaybackPrefsStore.rate(default: rate)))
        skipBack = PlaybackPrefsStore.skipBack(default: skipBack)
        skipForward = PlaybackPrefsStore.skipForward(default: skipForward)
        // Latency fix: bring the audio session up immediately when the controller is created
        // (RootView builds it at launch) so the route is hot before the user ever presses play.
        configureSession()
        // Pull + merge the user's iCloud progress/bookmarks into the local store BEFORE the app
        // reads the resume position (RootView constructs the controller first, then calls
        // ProgressStore.lastResume). Safe + no-op when iCloud is unavailable. Also starts
        // observing external changes so edits from other devices arrive live (see CloudSync).
        CloudSync.shared.start()
        // When iCloud merges in a change from another device (or a Restore happens), reload the
        // current book's bookmarks so the scrubber ticks / reader highlights stay in sync live.
        NotificationCenter.default.addObserver(
            forName: .readalongDataRestored, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reloadBookmarksFromStore() }
        }
        // The session is now activated ONCE (latency fix) instead of per-load, so we must handle
        // interruptions (Siri / alarms / another app grabbing audio) ourselves: tvOS deactivates
        // the session on `.began` and we re-activate on `.ended` (and resume if the system says so).
        // Without this, after an interruption `play()` would silently fail and audio would stay dead.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        }
    }

    /// React to an `AVAudioSession` interruption. On `.began` the system has already paused us, so
    /// reflect that in the UI. On `.ended` re-activate the (once-activated) session and resume
    /// playback when the interruption options include `.shouldResume` and we were playing.
    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            // System paused our audio; keep our state consistent (don't auto-resume on .ended
            // unless told to). Mirror a normal pause so the transport reflects reality. Remember
            // whether we were actually playing so `.ended` doesn't resume a user-paused book.
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying { pause() }
        case .ended:
            // Re-activate the session (it was deactivated during the interruption) OFF the main
            // thread so re-activation can't freeze the UI. Bypass the once-guard so this genuinely
            // re-activates; the resume below doesn't depend on the activation having completed.
            sessionQueue.async { try? AVAudioSession.sharedInstance().setActive(true) }
            // Only resume when the system says we may AND we were playing before the interruption —
            // otherwise an interruption that arrived while paused would start audio unbidden.
            if wasPlayingBeforeInterruption,
               let optsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt,
               AVAudioSession.InterruptionOptions(rawValue: optsRaw).contains(.shouldResume) {
                play()
            }
            wasPlayingBeforeInterruption = false
        @unknown default:
            break
        }
    }

    /// Re-read the current book's bookmarks from `BookmarkStore` (after an iCloud merge / Restore).
    private func reloadBookmarksFromStore() {
        guard let book else { return }
        bookmarks = BookmarkStore.list(for: book.id)
    }

    var currentChapter: Chapter? {
        guard let book, book.chapters.indices.contains(chapterIndex) else { return nil }
        return book.chapters[chapterIndex]
    }
    /// Display lines for the current chapter — long paragraphs are split into sentences
    /// with interpolated timings so the highlight advances and scrolls through them.
    private(set) var lines: [SyncSegment] = []

    var chapterTitle: String { currentChapter?.title ?? "" }
    /// Prefer the real audio file length for the current chapter; fall back to the sync duration.
    var duration: Double {
        guard let ch = currentChapter else { return 0 }
        if sharedAudio { return ch.duration }   // player holds the whole book; use the chapter's length
        if !virtual, let d = player?.duration, d > 0 { return d }
        return ch.duration
    }
    var segments: [SyncSegment] { lines }
    var progress: Double { duration > 0 ? min(1, currentTime / duration) : 0 }
    var hasNextChapter: Bool { (book?.chapters.count ?? 0) > chapterIndex + 1 }
    var hasPrevChapter: Bool { chapterIndex > 0 }

    var sleepRemaining: Double? { sleepAt.map { max(0, $0.timeIntervalSinceNow) } }
    /// True while end-of-chapter sleep is armed (drives the transport's "Chapter" label/tint).
    var sleepIsEndOfChapter: Bool { sleepAtChapterEnd }
    /// True when any sleep mode (minute timer OR end-of-chapter) is active — for accent tinting.
    var isSleepArmed: Bool { sleepAt != nil || sleepAtChapterEnd }

    /// Displayed active line. While the intro is holding, that's the synthetic intro
    /// line at displayed index 0; otherwise it's the real segment shifted by +1 to
    /// account for the prepended intro line.
    var activeIndex: Int {
        guard !lines.isEmpty else { return -1 }
        if introActive { return 0 }
        let i = realActiveIndex
        return i < 0 ? 0 : i + 1
    }

    /// Binary search over the real (audio) segments by chapter-relative `currentTime`.
    private var realActiveIndex: Int {
        let segs = audioSegments
        guard !segs.isEmpty else { return -1 }
        let t = currentTime
        var lo = 0, hi = segs.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if t < segs[mid].start { hi = mid - 1 }
            else if t >= segs[mid].end { lo = mid + 1 }
            else { return mid }
        }
        return max(0, min(segs.count - 1, lo - 1))
    }

    /// Fraction (0…1) of the way through the currently-active segment — for scrolling long paragraphs.
    var activeSegmentFraction: Double {
        if introActive { return min(1, max(0, currentTime / introDuration)) }
        let i = realActiveIndex
        guard audioSegments.indices.contains(i) else { return 0 }
        let s = audioSegments[i]
        return min(1, max(0, (currentTime - s.start) / s.duration))
    }

    var activeText: String {
        if introActive { return lines.first?.text ?? "" }
        let i = realActiveIndex
        return audioSegments.indices.contains(i) ? audioSegments[i].text : ""
    }

    // MARK: load

    func load(_ b: Book, chapterIndex idx: Int = 0, autoplay: Bool = false, startAt: Double = 0) {
        book = b
        bookmarks = BookmarkStore.list(for: b.id)
        let urls = Set(b.chapters.compactMap { $0.audioURL })
        sharedAudio = b.chapters.count > 1 && urls.count == 1 && b.chapters.allSatisfy { $0.audioURL != nil }
        player?.stop(); player = nil; loadedURL = nil
        registerRemoteCommands()
        observeVolumeIfNeeded()
        loadChapter(idx, autoplay: autoplay, startAt: startAt)
    }

    /// Load a chapter. `auto` marks an AUTOMATIC advance (the previous chapter just finished):
    /// only then do we run the synthetic chapter-intro hold before the spoken audio. Explicit
    /// user navigation (chapter chevrons, the chapter list, bookmarks, resume-on-launch) passes
    /// `auto: false` so playback starts immediately with no intro pause (latency fix).
    func loadChapter(_ idx: Int, autoplay: Bool = false, startAt: Double = 0, auto: Bool = false) {
        guard let book, book.chapters.indices.contains(idx) else { return }
        stopTimer(); cancelIntro()
        chapterIndex = idx
        let ch = book.chapters[idx]
        audioSegments = Self.displayLines(ch.segments)
        lines = withIntroLine(audioSegments, title: introTitle(for: idx))
        currentTime = max(0, min(ch.duration, startAt))
        isPlaying = false

        var url: URL?
        if let res = ch.audioResource { url = Bundle.main.url(forResource: res, withExtension: "wav") }
        else { url = ch.audioURL }

        if let url {
            // Reuse the existing player when the file is unchanged (shared combined audio);
            // otherwise (re)load it.
            if url != loadedURL || player == nil {
                player?.stop()
                configureSession()
                player = try? AVAudioPlayer(contentsOf: url)
                player?.enableRate = true
                player?.prepareToPlay()
                loadedURL = (player != nil) ? url : nil
            }
            virtual = (player == nil)
            player?.currentTime = ch.audioStart + currentTime    // chapter window into the file
        } else {
            player?.stop(); player = nil; loadedURL = nil; virtual = true
        }
        updateNowPlaying()
        // The brief chapter-intro hold runs ONLY on automatic advance into a fresh chapter
        // (`auto`); explicit play/navigation starts the audio immediately. The screenshot
        // harness (deep-link launch args) also skips the hold so shots aren't gated on it.
        if autoplay {
            let scripted = launchArg("playing") != nil || launchArg("time") != nil
            if auto && currentTime <= 0.01 && !scripted { playFromChapterStart() } else { play() }
        }
    }

    /// Synthetic intro line text for a chapter — its own title, or a generated
    /// "Chapter N" when the package didn't name it.
    private func introTitle(for idx: Int) -> String {
        let t = book?.chapters[idx].title.trimmingCharacters(in: .whitespaces) ?? ""
        return t.isEmpty ? "Chapter \(idx + 1)" : t
    }

    func nextChapter() { if hasNextChapter { loadChapter(chapterIndex + 1, autoplay: isPlaying); saveProgress() } }
    func prevChapter() { if hasPrevChapter { loadChapter(chapterIndex - 1, autoplay: isPlaying); saveProgress() } }

    /// Jump straight to a chapter by index (used by the all-chapters list). Explicit user
    /// navigation, so it starts immediately (no intro hold) and keeps the current play/pause
    /// state. No-op if the index is out of range or it's already the current chapter.
    func jumpToChapter(_ idx: Int) {
        guard let book, book.chapters.indices.contains(idx), idx != chapterIndex else { return }
        loadChapter(idx, autoplay: isPlaying)
        saveProgress()
    }

    /// Number of bookmarks in a given chapter (for the all-chapters list).
    func bookmarkCount(forChapter idx: Int) -> Int {
        bookmarks.reduce(0) { $0 + ($1.chapter == idx ? 1 : 0) }
    }

    // MARK: transport

    func play() {
        guard book != nil else { return }
        cancelIntro()
        if currentTime >= duration { currentTime = 0 }
        isPlaying = true
        lastTick = Date()
        if !virtual, let p = player {
            p.enableRate = true
            p.currentTime = (currentChapter?.audioStart ?? 0) + currentTime   // re-anchor in the file
            p.play(); p.rate = rate
        }
        startTimer()
        updateNowPlaying()
    }

    /// Begin a freshly-started chapter: show the synthetic intro line and hold for
    /// ~`introDuration` seconds (audio paused at the chapter start), then play the
    /// spoken audio from the chapter beginning.
    func playFromChapterStart() {
        guard book != nil else { return }
        cancelIntro()
        currentTime = 0
        isPlaying = true                 // transport reads as "playing" during the pause
        introActive = true
        lastTick = Date()
        if !virtual, let p = player {
            p.currentTime = currentChapter?.audioStart ?? 0   // parked at the chapter start
        }
        startTimer()                     // running, but `tick` is gated while introActive
        updateNowPlaying()
        let t = Timer(timeInterval: introDuration, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishIntro() }
        }
        RunLoop.main.add(t, forMode: .common)
        introTimer = t
    }

    /// Intro hold elapsed → start the real spoken audio from the chapter start.
    private func finishIntro() {
        guard introActive else { return }
        introActive = false
        introTimer?.invalidate(); introTimer = nil
        guard isPlaying else { return }
        lastTick = Date()
        if !virtual, let p = player {
            p.enableRate = true
            p.currentTime = (currentChapter?.audioStart ?? 0) + currentTime
            p.play(); p.rate = rate
        }
        updateNowPlaying()
    }

    private func cancelIntro() { introActive = false; introTimer?.invalidate(); introTimer = nil }

    func pause() {
        cancelIntro()
        isPlaying = false; player?.pause(); stopTimer(); saveProgress()
        updateNowPlaying()
    }
    /// A press during the brief intro hold skips it and starts the spoken audio immediately
    /// (the hold is meant to be interruptible); otherwise normal play/pause toggle.
    func toggle() {
        if introActive { play(); return }
        isPlaying ? pause() : play()
    }

    /// Preset skip-interval choices offered by the transport's press-and-hold chooser.
    let skipIntervals: [Double] = [10, 15, 30, 45, 60]

    /// Set the skip-back interval (drives the button glyph + the system skip-back command).
    /// Persisted (so it survives relaunch) and kept in sync with the Now Playing / remote
    /// skip interval.
    func setSkipBack(_ seconds: Double) {
        skipBack = seconds
        PlaybackPrefsStore.setSkipBack(seconds)   // persist so it survives relaunch
        MPRemoteCommandCenter.shared().skipBackwardCommand.preferredIntervals = [NSNumber(value: seconds)]
    }
    /// Set the skip-forward interval (drives the button glyph + the system skip-forward command).
    func setSkipForward(_ seconds: Double) {
        skipForward = seconds
        PlaybackPrefsStore.setSkipForward(seconds)   // persist so it survives relaunch
        MPRemoteCommandCenter.shared().skipForwardCommand.preferredIntervals = [NSNumber(value: seconds)]
    }

    func seekRelative(_ delta: Double) { seek(to: currentTime + delta) }
    /// Skip back, then snap to the start of the line we landed in so reading resumes
    /// at the beginning of that line.
    func seekBackward() { seek(to: snapToLineStart(currentTime - skipBack)) }
    /// Skip forward, then snap to the start of the line we landed in. When the skip would
    /// run off the end of the chapter, roll into the next chapter instead of bouncing back to
    /// the last line's start: `snapToLineStart` clamps to `duration` and then snaps to the
    /// containing (last) line, so without this a forward skip near a chapter end would land on —
    /// or even move backward to — the last line's start instead of advancing.
    func seekForward() {
        let raw = currentTime + skipForward
        // Past the chapter end: advance to the next chapter (matching auto-advance), or pin to
        // the end when there's no next chapter. Only when the raw target is genuinely beyond the
        // last line — an in-chapter skip still snaps to its line start as before.
        if raw >= duration, !audioSegments.isEmpty {
            if hasNextChapter { nextChapter() }
            else { seek(to: duration) }
            return
        }
        seek(to: snapToLineStart(raw))
    }

    /// Snap a chapter-relative time to the START of the (real) segment that contains it,
    /// using the same binary search as the highlight. Respects chapter-relative timing.
    private func snapToLineStart(_ t: Double) -> Double {
        let clamped = max(0, min(duration, t))
        let segs = audioSegments
        guard !segs.isEmpty else { return clamped }
        var lo = 0, hi = segs.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if clamped < segs[mid].start { hi = mid - 1 }
            else if clamped >= segs[mid].end { lo = mid + 1 }
            else { return segs[mid].start }
        }
        let i = max(0, min(segs.count - 1, lo - 1))
        return segs[i].start
    }

    func seek(to t: Double) {
        cancelIntro()
        currentTime = max(0, min(duration, t))
        player?.currentTime = (currentChapter?.audioStart ?? 0) + currentTime
        // Cancelling the intro above can leave us "playing" while the player is still parked
        // (seeking during the chapter-intro hold): resume it so the clock doesn't freeze with the
        // transport showing playback. No-op when paused or already running.
        if isPlaying, !virtual, let p = player, !p.isPlaying {
            p.enableRate = true
            p.play(); p.rate = rate
        }
        lastTick = Date()
        saveProgress()
        updateNowPlaying()
    }

    /// Set the rate, snapped to the 0.05 grid and clamped to the allowed range. Persisted so the
    /// chosen narration speed survives relaunch. A non-finite input (e.g. a corrupt `playbackRate.v1`
    /// pref that decoded to NaN, or NaN propagated through arithmetic) is treated as 1.0× rather than
    /// flowing through the clamp — `min`/`max` only neutralize NaN here by argument-order luck, so we
    /// guard explicitly so a bad value can never persist or silently snap the speed elsewhere.
    func setRate(_ r: Float) {
        let safe = r.isFinite ? r : 1.0
        let snapped = (safe / rateStep).rounded() * rateStep
        rate = min(maxRate, max(minRate, snapped))
        PlaybackPrefsStore.setRate(rate)
        if !virtual, isPlaying, !introActive { player?.rate = rate }
        updateNowPlaying()
    }
    /// Transport pill: jump to the next preset above the current rate. Wraps to the slowest preset
    /// when already AT the top preset. From a *custom* rate ABOVE the top preset (the fine picker
    /// reaches `maxRate`, beyond the 2.0× top preset) it snaps DOWN to the top preset instead of
    /// wrapping all the way to the slowest — the old `?? speeds.first!` made e.g. 2.5× jump to 0.5×.
    func cycleSpeed() {
        if let next = speeds.first(where: { $0 > rate + 0.001 }) {
            setRate(next)                       // a preset above us → step up
        } else if let top = speeds.last, rate > top + 0.001 {
            setRate(top)                        // above the top preset → drop to the top preset
        } else {
            setRate(speeds.first!)              // at the top preset → wrap to the slowest
        }
    }
    /// Settings stepper: nudge by one fine step (custom speeds between presets).
    func nudgeRate(_ steps: Int) { setRate(rate + Float(steps) * rateStep) }

    // MARK: sleep timer

    func setSleep(minutes: Int?) {
        sleepAtChapterEnd = false        // minute timer and end-of-chapter are mutually exclusive
        if let minutes { sleepAt = Date().addingTimeInterval(Double(minutes) * 60) }
        else { sleepAt = nil }
    }

    /// Arm "sleep at end of chapter": let the current chapter finish, then pause (don't
    /// auto-advance). Clears any running minute timer so only one sleep mode is active.
    func setSleepEndOfChapter() {
        sleepAt = nil
        sleepAtChapterEnd = true
    }

    /// Turn off every sleep mode (minute timer + end-of-chapter).
    func clearSleep() {
        sleepAt = nil
        sleepAtChapterEnd = false
    }

    // MARK: bookmarks

    var hasBookmarks: Bool { !bookmarks.isEmpty }

    /// Seconds within which a bookmark counts as "at" the current position. Matches
    /// `BookmarkStore`'s add/remove de-dupe tolerance AND is reused as the next/prev-bookmark
    /// threshold so the "you're on this bookmark" band and the "there's a next/prev one" band can't
    /// overlap — previously `isBookmarkedHere` (1.0s) and the ±0.6s jump threshold disagreed, so a
    /// bookmark 0.6–1.0s away read as BOTH current and "next" (next-button enabled but jumping there
    /// barely moved).
    static let bookmarkHereTolerance: Double = 1.0

    /// Is there a bookmark at (about) the current position in the current chapter?
    var isBookmarkedHere: Bool {
        bookmarks.contains { $0.chapter == chapterIndex
            && abs($0.time - currentTime) < Self.bookmarkHereTolerance }
    }

    /// Bookmark positions (0…1) within the CURRENT chapter — drives the scrubber ticks.
    var bookmarkFractions: [Double] {
        let d = duration
        guard d > 0 else { return [] }
        return bookmarks.filter { $0.chapter == chapterIndex }.map { min(1, max(0, $0.time / d)) }
    }

    /// Display-line indices (in `lines`) that sit on a bookmark in the current chapter, so the
    /// reader can box-highlight the bookmarked passage.
    var bookmarkedLineIndices: Set<Int> {
        var result = Set<Int>()
        if !audioSegments.isEmpty {
            let offset = max(0, lines.count - audioSegments.count)   // +1 for the prepended intro line
            for m in bookmarks where m.chapter == chapterIndex {
                result.insert(realIndex(forTime: m.time) + offset)
            }
        }
        if let dbg = Int(launchArg("bookmarkline") ?? "") { result.insert(dbg) }   // screenshot hook
        return result
    }

    /// Index of the real (audio) segment containing `t` (chapter-relative). Excludes the intro line.
    private func realIndex(forTime t: Double) -> Int {
        let segs = audioSegments
        guard !segs.isEmpty else { return 0 }
        var lo = 0, hi = segs.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if t < segs[mid].start { hi = mid - 1 }
            else if t >= segs[mid].end { lo = mid + 1 }
            else { return mid }
        }
        return max(0, min(segs.count - 1, lo - 1))
    }

    /// Toggle a bookmark on a specific DISPLAY line (an index into `lines`, which has the
    /// synthetic intro line prepended at 0). Resolves the line to its real segment's
    /// chapter-relative start time, then adds/removes a bookmark there — same add/remove logic
    /// as `toggleBookmark()`. Used by Focus mode's press-and-hold on the focused line.
    func toggleBookmarkAtLine(_ displayIndex: Int) {
        guard let book else { return }
        // Map display index → real (audio) segment index by removing the intro-line offset.
        let offset = max(0, lines.count - audioSegments.count)   // +1 for the prepended intro line
        let realIdx = displayIndex - offset
        // Land any line before the first real segment (e.g. the intro line) on the chapter start.
        let t = audioSegments.indices.contains(realIdx) ? audioSegments[realIdx].start : 0
        if bookmarks.contains(where: { $0.chapter == chapterIndex && abs($0.time - t) < 1.0 }) {
            BookmarkStore.remove(bookId: book.id, chapter: chapterIndex, time: t)
        } else {
            BookmarkStore.add(bookId: book.id, chapter: chapterIndex, time: t)
        }
        bookmarks = BookmarkStore.list(for: book.id)
    }

    /// Add a bookmark at the current spot, or remove the one we're sitting on.
    func toggleBookmark() {
        guard let book else { return }
        if isBookmarkedHere {
            BookmarkStore.remove(bookId: book.id, chapter: chapterIndex, time: currentTime)
        } else {
            BookmarkStore.add(bookId: book.id, chapter: chapterIndex, time: currentTime)
        }
        bookmarks = BookmarkStore.list(for: book.id)
    }

    func nextBookmark() { jumpBookmark(forward: true) }
    func prevBookmark() { jumpBookmark(forward: false) }

    /// Is there a bookmark AFTER the current spot, in reading order (no wrap)? Grays the
    /// next-bookmark button when you're at the last one — same as the next-chapter chevron. Uses the
    /// same tolerance as `isBookmarkedHere` so a bookmark we're sitting ON isn't also offered as the
    /// "next" one.
    var hasNextBookmark: Bool {
        bookmarks.contains { $0.chapter > chapterIndex
            || ($0.chapter == chapterIndex && $0.time > currentTime + Self.bookmarkHereTolerance) }
    }
    /// Is there a bookmark BEFORE the current spot (no wrap)? Grays the previous-bookmark button.
    var hasPrevBookmark: Bool {
        bookmarks.contains { $0.chapter < chapterIndex
            || ($0.chapter == chapterIndex && $0.time < currentTime - Self.bookmarkHereTolerance) }
    }

    /// Title of the chapter a bookmark lives in (for the bookmarks list); falls back to a
    /// generated "Chapter N" when the chapter index is out of range or unnamed.
    func chapterTitle(forChapter idx: Int) -> String {
        guard let book, book.chapters.indices.contains(idx) else { return "Chapter \(idx + 1)" }
        let t = book.chapters[idx].title.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "Chapter \(idx + 1)" : t
    }

    /// Jump straight to a specific bookmark (used by the bookmarks list). Loads the bookmark's
    /// chapter if it differs from the current one, otherwise just seeks.
    func jump(to bookmark: BookmarkStore.Bookmark) {
        if bookmark.chapter != chapterIndex {
            loadChapter(bookmark.chapter, autoplay: isPlaying, startAt: bookmark.time)
        } else {
            seek(to: bookmark.time)
        }
    }

    /// Delete a specific bookmark (used by the bookmarks list), then refresh the in-memory list.
    func removeBookmark(_ bookmark: BookmarkStore.Bookmark) {
        guard let book else { return }
        BookmarkStore.remove(bookId: book.id, chapter: bookmark.chapter, time: bookmark.time)
        bookmarks = BookmarkStore.list(for: book.id)
    }

    /// Jump to the next/previous bookmark in reading order, wrapping around the ends.
    private func jumpBookmark(forward: Bool) {
        guard !bookmarks.isEmpty else { return }
        let target: BookmarkStore.Bookmark?
        let tol = Self.bookmarkHereTolerance   // same band as isBookmarkedHere (no overlap / re-pick)
        if forward {
            target = bookmarks.first { $0.chapter > chapterIndex
                || ($0.chapter == chapterIndex && $0.time > currentTime + tol) } ?? bookmarks.first
        } else {
            target = bookmarks.last { $0.chapter < chapterIndex
                || ($0.chapter == chapterIndex && $0.time < currentTime - tol) } ?? bookmarks.last
        }
        guard let b = target else { return }
        if b.chapter != chapterIndex { loadChapter(b.chapter, autoplay: isPlaying, startAt: b.time) }
        else { seek(to: b.time) }
    }

    // MARK: clock

    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    private func stopTimer() { timer?.invalidate(); timer = nil }

    private func tick() {
        guard isPlaying else { return }
        if let at = sleepAt, Date() >= at { sleepAt = nil; pause(); return }
        if introActive { return }   // holding on the intro line — don't advance the clock yet
        if virtual {
            let now = Date()
            currentTime = min(duration, currentTime + now.timeIntervalSince(lastTick ?? now) * Double(rate))
            lastTick = now
            if currentTime >= duration - 0.01 { advanceOrStop() }
        } else if let p = player {
            currentTime = p.currentTime - (currentChapter?.audioStart ?? 0)
            if sharedAudio {
                // One file spans every chapter: advance at the chapter's end window
                // (the player keeps running into the next chapter's audio).
                if currentTime >= duration - 0.05 { advanceOrStop() }
            } else if !p.isPlaying, p.currentTime >= max(0, p.duration - 0.4) {
                // Separate per-chapter file: end when the player actually finishes.
                advanceOrStop()
            }
        }
        saveProgressThrottled()
    }

    // MARK: progress persistence

    /// Persist the current book/chapter/position so the app resumes here next launch.
    func saveProgress() {
        guard let book else { return }
        ProgressStore.save(bookId: book.id, chapter: chapterIndex, time: currentTime)
        lastSave = Date()
    }

    /// Save at most once every `minInterval` seconds — called from the playback tick
    /// so a long listen is checkpointed without hammering `UserDefaults` 20×/second.
    private func saveProgressThrottled(_ minInterval: TimeInterval = 5) {
        if Date().timeIntervalSince(lastSave) >= minInterval { saveProgress() }
    }

    private func advanceOrStop() {
        // End-of-chapter sleep: the chapter just finished, so stop here instead of rolling
        // into the next one. It's a one-shot — clear the flag so the next play is normal.
        // (Pin currentTime to the end so the scrubber reads as completed, like a natural stop.)
        if sleepAtChapterEnd {
            sleepAtChapterEnd = false
            currentTime = duration
            pause()
            return
        }
        if hasNextChapter { loadChapter(chapterIndex + 1, autoplay: true, auto: true) }   // auto-advance → brief intro hold
        else { currentTime = duration; pause() }
    }

    /// Configure + activate the shared audio session ONCE (latency fix), OFF the main thread so the
    /// UI never blocks on it (Apple: activating on the main thread "can lead to UI unresponsiveness").
    /// Setting the category + activating the session both hop to `sessionQueue`; we flip
    /// `sessionActivated` synchronously on dispatch so it's only ever scheduled once and never re-run
    /// on chapter loads. Keeping the session hot means the first `play()` starts immediately.
    private func configureSession() {
        guard !sessionActivated else { return }
        sessionActivated = true
        sessionQueue.async {
            let s = AVAudioSession.sharedInstance()
            try? s.setCategory(.playback, mode: .spokenAudio)
            try? s.setActive(true)
        }
    }

    /// Start watching the system output volume (once) so the UI can warn when it's muted.
    private func observeVolumeIfNeeded() {
        guard volumeObservation == nil else { return }
        let s = AVAudioSession.sharedInstance()
        configureSession()          // ensure the session is up (no-op if already activated)
        outputVolume = s.outputVolume
        volumeObservation = s.observe(\.outputVolume, options: [.new]) { [weak self] session, _ in
            let v = session.outputVolume
            Task { @MainActor in self?.outputVolume = v }
        }
    }

    // MARK: display-line splitting (long paragraphs → sentences)

    static func displayLines(_ segs: [SyncSegment]) -> [SyncSegment] {
        var out: [SyncSegment] = []
        for seg in segs {
            let sentences = splitSentences(seg.text)
            if sentences.count <= 1 || seg.text.count < 150 {
                out.append(SyncSegment(index: out.count, start: seg.start, end: seg.end, text: seg.text))
            } else {
                let total = Double(sentences.reduce(0) { $0 + $1.count })
                var t = seg.start
                for (k, sent) in sentences.enumerated() {
                    let dur = (seg.end - seg.start) * Double(sent.count) / max(1, total)
                    let end = (k == sentences.count - 1) ? seg.end : t + dur
                    out.append(SyncSegment(index: out.count, start: t, end: end, text: sent))
                    t = end
                }
            }
        }
        return out.isEmpty ? segs : out
    }

    static func splitSentences(_ s: String) -> [String] {
        var result: [String] = []
        s.enumerateSubstrings(in: s.startIndex..., options: .bySentences) { sub, _, _, _ in
            if let t = sub?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                result.append(t)
            }
        }
        return result.isEmpty ? [s] : result
    }

    /// Prepend a synthetic chapter-intro line (occupying `[0, introDuration)`) to the
    /// displayed lines and re-index the real segments to follow it. The real segments
    /// keep their original `start`/`end` times so the rest of the chapter stays in sync;
    /// only their display `index` shifts by +1.
    private func withIntroLine(_ segs: [SyncSegment], title: String) -> [SyncSegment] {
        let intro = SyncSegment(index: 0, start: 0, end: introDuration, text: title)
        let shifted = segs.map {
            SyncSegment(index: $0.index + 1, start: $0.start, end: $0.end, text: $0.text)
        }
        return [intro] + shifted
    }

    // MARK: - Remote command center + Now Playing
    //
    // NOTE: the Siri Remote's dedicated MUTE button is a TV / HDMI-CEC volume control
    // handled by the television (not a media remote command), so an app cannot intercept
    // it — mute cannot be handled in-app. Play/pause, skip, and Control Center routing
    // below DO reach the app even when the reader view isn't focused.

    private func registerRemoteCommands() {
        guard !remoteCommandsRegistered else { updateNowPlaying(); return }
        remoteCommandsRegistered = true
        let cc = MPRemoteCommandCenter.shared()

        // Remote command handlers are delivered on the main thread, so hop onto the main
        // actor and run the matching controller method. We re-resolve the live controller
        // from the environment-held instance via a weak capture.
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }; return .success
        }
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == false { self?.play() } }; return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == true { self?.pause() } }; return .success
        }
        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [NSNumber(value: skipForward)]
        cc.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seekForward() }; return .success
        }
        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipBack)]
        cc.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seekBackward() }; return .success
        }

        updateNowPlaying()
    }

    /// Keep the system Now Playing info (Control Center / TV overlay) current. Called on
    /// load, play, pause, seek, rate change, and chapter change.
    private func updateNowPlaying() {
        guard let book else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: chapterTitle.isEmpty ? book.title : "\(book.title) — \(chapterTitle)",
            MPMediaItemPropertyArtist: book.author,
            MPMediaItemPropertyAlbumTitle: book.title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: (isPlaying && !introActive) ? Double(rate) : 0,
        ]
        if let i = book.chapters.firstIndex(where: { $0.id == currentChapter?.id }) {
            info[MPNowPlayingInfoPropertyChapterNumber] = i
            info[MPNowPlayingInfoPropertyChapterCount] = book.chapters.count
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

