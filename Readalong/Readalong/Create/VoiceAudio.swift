import Foundation
import AVFoundation
import Observation

/// Small audio helpers for the Voice Lab: play a WAV clip, and (where possible) record a voice
/// sample from a connected input.
///
/// tvOS reality, surfaced honestly in the UI:
///   * Playback works everywhere (AirPlay/HDMI/AirPods).
///   * Recording requires an **available audio input**. The Apple TV has **no built-in mic**, and
///     the **Siri Remote's mic is not accessible to apps** — so recording only works when the user
///     has a Bluetooth input connected (e.g. AirPods). `inputAvailable` reflects that, and the
///     clone UI gates the record path on it and steers to the Wi-Fi upload fallback otherwise.

/// Plays a WAV clip (the saved voice sample or a freshly synthesized test phrase). Observable so a
/// view can show a play/stop state.
@MainActor
@Observable
final class VoiceSamplePlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var isPlaying = false
    private var player: AVAudioPlayer?

    /// Serial background queue for `AVAudioSession` work. Activating the session on the main thread
    /// can freeze the UI (Apple's own warning) — the user reported the screen frozen with no feedback
    /// when pressing a voice to audition. So we decode the clip on the main actor (fast, and the
    /// failure path the caller needs synchronously), set `isPlaying` for instant feedback, then hop
    /// the (potentially blocking) session activation off-main and start the player there.
    private let sessionQueue = DispatchQueue(label: "com.readalong.voicesample.session")

    /// Play WAV bytes. Decodes synchronously (so we can return false on undecodable bytes for the
    /// caller's friendly message) but activates the audio session OFF the main thread, so auditioning
    /// a voice gives immediate UI feedback and never hangs. Returns false only when the bytes can't be
    /// decoded into a player.
    @discardableResult
    func play(_ data: Data) -> Bool {
        stop()
        guard let p = try? AVAudioPlayer(data: data) else { return false }
        p.delegate = self
        player = p
        isPlaying = true                      // instant feedback; the UI reflects "playing" right away
        // Activate the session off-main, then kick the player. Both `setActive` and `play()` are
        // safe off the main thread; we only touch shared state (`isPlaying`/`player`) back on main.
        sessionQueue.async { [weak self, weak p] in
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback)
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                // Session couldn't activate — reflect that we're not actually playing.
                Task { @MainActor in self?.isPlaying = false }
                return
            }
            guard let p, p.prepareToPlay(), p.play() else {
                Task { @MainActor in if self?.player === p { self?.isPlaying = false } }
                return
            }
        }
        return true
    }

    /// Play a clip from a file URL (the saved sample).
    @discardableResult
    func play(url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return play(data)
    }

    func stop() {
        let p = player
        player = nil
        isPlaying = false
        // Stop on the same serial queue the play was kicked from, so a stop issued right after a
        // play is ordered AFTER it (otherwise a still-pending background `play()` could resurrect
        // audio after `stop()`).
        sessionQueue.async { p?.stop() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.isPlaying = false; self.player = nil }
    }
}

/// Records a voice sample to a WAV file — only usable when an audio input is available (AirPods,
/// etc.). Produces 24kHz/16-bit/mono PCM WAV, the format DashScope enrollment wants.
@MainActor
@Observable
final class VoiceRecorder: NSObject, AVAudioRecorderDelegate {
    private(set) var isRecording = false
    /// Set when recording stops with a finished file; the caller reads its bytes to enroll.
    private(set) var recordedURL: URL?
    private(set) var lastError: String?

    private var recorder: AVAudioRecorder?

    /// Whether the device currently has an audio input route the app can record from. The Apple TV
    /// has no built-in mic and the Siri Remote mic is off-limits to apps, so this is typically
    /// false unless a Bluetooth mic (AirPods) is connected. The clone UI checks this before
    /// offering the record path.
    static var inputAvailable: Bool {
        // `isInputAvailable` is the system's own answer to "can we capture audio right now?".
        AVAudioSession.sharedInstance().isInputAvailable
    }

    /// Ask for mic permission (no-op-friendly: completes false if recording isn't possible).
    func requestPermission() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplication.requestRecordPermission { granted in cont.resume(returning: granted) }
        }
    }

    /// Begin recording to a fresh temp WAV. Returns false (and sets `lastError`) if no input is
    /// available or the session/recorder can't start.
    @discardableResult
    func start() -> Bool {
        guard Self.inputAvailable else {
            lastError = "No microphone is available. Connect AirPods, or upload a sample over Wi-Fi."
            return false
        }
        stop()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-sample-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 24_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
        ]
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord)
            try AVAudioSession.sharedInstance().setActive(true)
            let r = try AVAudioRecorder(url: url, settings: settings)
            r.delegate = self
            guard r.prepareToRecord(), r.record() else {
                lastError = "Couldn't start recording. Try again."
                return false
            }
            recorder = r
            recordedURL = nil
            lastError = nil
            isRecording = true
            return true
        } catch {
            lastError = "Couldn't start recording: \(error.localizedDescription)"
            return false
        }
    }

    /// Stop recording; `recordedURL` is set in the delegate callback once the file is finalized.
    func stop() {
        recorder?.stop()
        recorder = nil
        isRecording = false
    }

    /// Read the recorded WAV bytes (after a successful stop), or nil if none.
    func recordedData() -> Data? {
        guard let url = recordedURL else { return nil }
        return try? Data(contentsOf: url)
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let url = recorder.url
        Task { @MainActor in
            self.isRecording = false
            self.recordedURL = flag ? url : nil
            if !flag { self.lastError = "Recording didn't finish cleanly. Try again." }
        }
    }
}
