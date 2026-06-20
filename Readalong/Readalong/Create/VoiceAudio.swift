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
///
/// Latency note (the user reported previews "take so long to actually start that it is annoying"):
/// the only slow part of audio playback is configuring + activating the shared `AVAudioSession`,
/// which can block. Previously that happened on EVERY `play()` (off the main thread, so the UI
/// didn't freeze, but the *sound* lagged by the activation time). These clips are tiny local
/// files, so there's no reason for any delay. We now:
///   * activate the session exactly ONCE (the first play), then keep it active and skip the
///     setCategory/setActive on every subsequent play, and
///   * decode + `prepareToPlay()` + `play()` synchronously on the main actor, so a bundled/cached
///     WAV auditions effectively instantly.
/// The first audition pays a tiny one-time activation cost; every one after is immediate.
@MainActor
@Observable
final class VoiceSamplePlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var isPlaying = false
    private var player: AVAudioPlayer?
    /// Whether we've already activated the playback session in this process. After the first
    /// successful activation we leave the session active and don't touch it again, so repeat
    /// previews start with zero session overhead.
    private var sessionReady = false

    /// Configure + activate the shared session for playback, but only the first time. Cheap and
    /// idempotent thereafter. Returns false only if the very first activation fails.
    @discardableResult
    private func ensureSession() -> Bool {
        guard !sessionReady else { return true }
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback)
            try s.setActive(true)
            sessionReady = true
            return true
        } catch {
            return false
        }
    }

    /// Play WAV bytes. Activates the session once (no-op after the first time), then decodes and
    /// starts playback immediately — so auditioning a cached/bundled clip is effectively instant.
    /// Returns false only when the bytes can't be decoded or the (one-time) session activation fails.
    @discardableResult
    func play(_ data: Data) -> Bool {
        stop()
        guard ensureSession() else { return false }
        guard let p = try? AVAudioPlayer(data: data) else { return false }
        p.delegate = self
        p.prepareToPlay()
        guard p.play() else { return false }
        player = p
        isPlaying = true
        return true
    }

    /// Play a clip from a file URL (the saved sample).
    @discardableResult
    func play(url: URL) -> Bool {
        stop()
        guard ensureSession() else { return false }
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return false }
        p.delegate = self
        p.prepareToPlay()
        guard p.play() else { return false }
        player = p
        isPlaying = true
        return true
    }

    func stop() {
        player?.stop()
        player = nil
        isPlaying = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.isPlaying = false; self.player = nil }
    }
}

/// Records a voice sample to a WAV file from whatever audio input tvOS exposes to the app — AirPods
/// (or other Bluetooth mics) for sure, and the Siri Remote mic where the running SDK surfaces it as
/// an input route. Produces 24kHz/16-bit/mono PCM WAV, the format DashScope enrollment wants.
///
/// tvOS honesty (kept in the UI too):
///   * The Apple TV has no built-in mic. Recording needs `NSMicrophoneUsageDescription` in Info.plist
///     (added) AND record permission granted AND a live input route.
///   * AirPods / Bluetooth mics work as a normal capture input once permission is granted.
///   * The Siri Remote mic: Apple has stated tvOS apps can capture from it for in-app voice input,
///     but it is exposed (if at all) only as an `AVAudioSession` input route while the app holds the
///     session active — there is NO always-on / hands-free capture, and on some SDKs/remotes it may
///     not surface as a recordable input at all. We set the category to allow Bluetooth and attempt
///     it; `inputAvailable` reflects the system's own answer. See the `// VERIFY ON DEVICE` note in
///     `start()`.
@MainActor
@Observable
final class VoiceRecorder: NSObject, AVAudioRecorderDelegate {
    private(set) var isRecording = false
    /// Set when recording stops with a finished file; the caller reads its bytes to enroll.
    private(set) var recordedURL: URL?
    private(set) var lastError: String?

    private var recorder: AVAudioRecorder?

    /// Whether the device currently has an audio input route the app can record from. With mic
    /// permission granted this is true when AirPods/Bluetooth mic is connected (and, where the SDK
    /// exposes it, the Siri Remote mic). The clone UI checks this before offering the record path and
    /// otherwise steers to the Wi-Fi/phone upload.
    ///
    /// We prime the session category to `.playAndRecord` with Bluetooth allowed before asking, so a
    /// connected AirPods input is actually counted (a bare `.playback`/inactive session can report no
    /// input even when AirPods are present). Safe to call repeatedly.
    static var inputAvailable: Bool {
        let s = AVAudioSession.sharedInstance()
        // Best-effort: ensure the route is evaluated with capture allowed. Ignore failures — we only
        // read `isInputAvailable`, the system's own answer to "can we capture right now?".
        // (`.defaultToSpeaker` is iOS-only / unavailable on tvOS, so we don't use it here.)
        try? s.setCategory(.playAndRecord, options: [.allowBluetoothHFP, .allowBluetoothA2DP])
        return s.isInputAvailable
    }

    /// Ask for mic permission (no-op-friendly: completes false if recording isn't possible). Requires
    /// `NSMicrophoneUsageDescription` in Info.plist — without it the system denies immediately.
    func requestPermission() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplication.requestRecordPermission { granted in cont.resume(returning: granted) }
        }
    }

    /// Begin recording to a fresh temp WAV. Returns false (and sets `lastError`) if no input is
    /// available or the session/recorder can't start. Assumes permission was already granted by the
    /// caller (`requestPermission()`).
    @discardableResult
    func start() -> Bool {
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
            // Configure for capture with Bluetooth (AirPods) and any remote mic the SDK exposes, then
            // activate. The session must be active for `isInputAvailable` to reflect the live route.
            // VERIFY ON DEVICE: whether the Siri Remote mic appears here as a usable input depends on
            // the tvOS SDK/remote — AirPods are the reliable path; the remote may not surface at all.
            let session = AVAudioSession.sharedInstance()
            // `.allowBluetoothHFP` (the non-deprecated name for the old `.allowBluetooth`) admits
            // AirPods/headset mics as a capture route. `.defaultToSpeaker` is iOS-only — not used here.
            try session.setCategory(.playAndRecord,
                                    options: [.allowBluetoothHFP, .allowBluetoothA2DP])
            try session.setActive(true)
            guard session.isInputAvailable else {
                lastError = "No microphone is available. Connect AirPods (or use the remote mic if your Apple TV supports it), or upload a sample over Wi-Fi."
                return false
            }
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
