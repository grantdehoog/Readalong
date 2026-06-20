import SwiftUI

// MARK: - Clone your voice

/// Clone a voice from a reference recording, two ways:
///   (a) **Record via a connected mic** (AirPods etc.) — only offered when an input is available.
///       The Apple TV has no built-in mic and the Siri Remote mic is off-limits to apps, so this
///       path is disabled with a clear explanation when no input is present, steering to (b).
///   (b) **Open the address on a phone/computer over Wi-Fi** — reuses the LAN `UploadServer` in
///       voice-sample mode; the user records *on their phone* (in the browser) or uploads a WAV.
///
/// Either way, the sample is sent to `DashScopeClient.enrollVoice` (inline base64, matching the
/// proven Python `VoiceEnrollmentClient`), and the returned voice id is saved as a cloned voice.
///
/// ## Layout (why it's built the way it is)
/// tvOS's focus engine only scrolls a `ScrollView` when focus lands on an *off-screen focusable*
/// element. The address + QR have no focusable control, so if they lived inside the scroll body and
/// fell below the fold the remote literally couldn't reveal them ("can't scroll down to see the QR").
/// To make them **always visible without any scroll**, the connect band (URL + QR) is a *fixed* region
/// pinned to the top of the sheet, *outside* the `ScrollView`. The scroll body holds the name field,
/// the read-aloud script, the record-on-TV path, status, the enroll button, and finally the
/// `Cancel/Done` action row — placed at the END of the scroll content (NOT a floating bottom bar), so
/// it can never overlap the cards above it (the app-wide rule: action buttons go at the very end).
struct CloneVoiceSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(ApiKeyStore.self) private var apiKeys
    @Environment(VoiceStore.self) private var voices

    @State private var name = ""
    @State private var server = UploadServer()
    @State private var recorder = VoiceRecorder()
    @State private var player = VoiceSamplePlayer()

    /// A pending sample to enroll (from record or upload). As soon as one ARRIVES we kick off
    /// enrollment automatically in the background — the user doesn't have to press a button.
    @State private var pendingSample: Data?
    @State private var pendingSource = ""        // "recording" or "upload" (for copy)
    @State private var enrolling = false
    /// Guards against a double-enroll: set the instant we begin enrolling a given sample, cleared
    /// when that attempt finishes (success or failure). Both the auto-enroll trigger and the manual
    /// retry button check this so two Tasks can never run at once.
    @State private var enrollStarted = false
    @State private var status: String?
    @State private var done: Voice?
    @State private var error: String?

    private var inputAvailable: Bool { VoiceRecorder.inputAvailable }
    /// The manual "Create cloned voice" button is a RETRY/fallback path: auto-enroll fires on arrival,
    /// so this is only needed if that failed. Enabled when we have a sample and aren't mid-enroll.
    private var canEnroll: Bool { pendingSample != nil && !enrolling }

    /// The exact passage we ask the user to read. Shown identically on the phone page (so what they
    /// read matches what they see here). Deliberately varied — calm narration, a question with feeling,
    /// a confident line, and a number — so the clone captures range, not a monotone.
    static let sampleScript = """
    The harbor was quiet that morning — grey, still, and waiting.
    “Are you sure about this?” she asked, half laughing, half afraid.
    He looked out at the water for a long moment. “I’ve never been more sure of anything in my life.”
    There were three boats left at the dock, and exactly one chance to make it right.
    """

    var body: some View {
        ZStack {
            BackgroundBlooms()

            VStack(spacing: 0) {
                SheetHeader(title: "Clone your voice",
                            subtitle: "Capture ~10–30 seconds of clean speech, name it, and we’ll create a voice that sounds like it.")
                    .frame(maxWidth: 1100, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Layout.edgeH)
                    .padding(.top, 44)
                    .padding(.bottom, 18)

                // FIXED, ALWAYS-VISIBLE connect band: the address + a large QR. Kept outside the
                // ScrollView so it's fully on screen the moment the sheet opens — no scroll needed.
                // Hidden once a voice has been created (the success state takes over the body).
                if done == nil {
                    connectBand
                        .frame(maxWidth: 1100, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Layout.edgeH)
                        .padding(.bottom, 8)
                }

                // SCROLLING detail: name, the read-aloud script, record-on-TV, status, enroll.
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        if let done {
                            successCard(done)
                        } else {
                            WarningNote("Clone quality depends on a clean sample: record somewhere quiet, single speaker, no music. Accepted formats: WAV, M4A, MP3, or AAC — WAV, mono, 24 kHz or higher works best.")

                            // What to read — the heart of a good clone. Prominent so the user reads
                            // THIS while recording (on TV or phone).
                            scriptCard

                            // Name the voice.
                            card(title: "Name", icon: "textformat") {
                                SecureishField(placeholder: "e.g. My voice", text: $name)
                            }

                            // Path A: record via a connected mic (gated on input availability).
                            recordCard

                            // Pending sample → preview + enroll.
                            if pendingSample != nil {
                                enrollCard
                            }

                            if let error {
                                Label(error, systemImage: "exclamationmark.triangle.fill")
                                    .font(.system(size: 20)).foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        // Final action row — at the END of the content, NOT a floating bar, so it can
                        // never overlap the script/cards above (the user's rule: Cancel at the very end).
                        HStack(spacing: 18) {
                            Spacer(minLength: 0)
                            Button(done != nil ? "Done" : "Cancel") { dismiss() }
                                .buttonStyle(.glassProminent).tint(Brand.accent)
                                .font(.system(size: 26, weight: .semibold))
                        }
                        .padding(.top, 8)
                        .focusSection()
                    }
                    .frame(maxWidth: 1100, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Layout.edgeH)
                    .padding(.top, 8)
                    .padding(.bottom, Layout.edgeV)
                }
            }
        }
        .onExitCommand { dismiss() }
        .onAppear { server.startVoiceSampleMode() }
        .onDisappear { server.stop(); recorder.stop(); player.stop() }
        // A sample arriving over Wi-Fi (uploaded or recorded on the phone) becomes the pending sample
        // and AUTO-ENROLLS — no button press required.
        .onChange(of: server.receivedVoiceSample) { _, data in
            if let data { sampleArrived(data, from: "upload") }
        }
    }

    // MARK: connect band (fixed, always visible)

    /// The always-on-screen "open this address" region: a left column with the prompt + URL +
    /// live status, and a large QR on the right on a white card. No scroll required to see it.
    private var connectBand: some View {
        HStack(alignment: .center, spacing: 40) {
            VStack(alignment: .leading, spacing: 10) {
                Label("Record on your phone — or upload a WAV", systemImage: "iphone")
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(.primary)
                Text("On a phone or computer on the same Wi-Fi, open the address below (or scan the code). You can record right in the browser, or send a WAV. It arrives here automatically.")
                    .font(.system(size: 19)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let url = server.urlString {
                    Text("OPEN ON YOUR DEVICE").font(.system(size: 15, weight: .bold)).tracking(1.5)
                        .foregroundStyle(.secondary).padding(.top, 6)
                    Text(url)
                        .font(.system(size: 32, weight: .bold, design: .monospaced))
                        .foregroundStyle(Brand.accent)
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                Label(server.status, systemImage: server.receivedVoiceSample != nil ? "checkmark.circle.fill" : "wifi")
                    .font(.system(size: 18))
                    .foregroundStyle(server.receivedVoiceSample != nil ? Brand.accent : .secondary)
                    .padding(.top, 2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            // Large QR on a white rounded card. Fixed 230pt with 18pt inset → ~266pt card; nothing
            // clips it because it lives in the fixed band, not below a scroll fold.
            if let url = server.urlString, let qr = QRImage.make(url) {
                qr.resizable()
                    .interpolation(.none)
                    .frame(width: 230, height: 230)
                    .padding(18)
                    .background(.white, in: .rect(cornerRadius: 22))
                    .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(scheme.hairline, lineWidth: 1))
                    .accessibilityLabel("QR code for the upload address")
            }
        }
        .padding(.horizontal, 30).padding(.vertical, 22)
        .background(scheme.panelFill, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
    }

    // MARK: cards

    /// The read-aloud prompt + script, framed exactly as asked: read it however you want the book to
    /// sound. The passage is shown as a quoted card so it reads as a script, not body copy.
    private var scriptCard: some View {
        card(title: "Read it however you want your book to sound", icon: "text.quote") {
            VStack(alignment: .leading, spacing: 14) {
                Text("Use the tone, pace, and feeling you want for the whole audiobook.")
                    .font(.system(size: 20, weight: .medium)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(Self.sampleScript)
                    .font(.system(size: 26, weight: .regular, design: .serif))
                    .foregroundStyle(.primary)
                    .lineSpacing(8)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 22).padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(scheme.controlFill, in: .rect(cornerRadius: 18))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .strokeBorder(Brand.accent.opacity(0.35), lineWidth: 1)
                    )

                Text("Read it once through, naturally, like you’re narrating to a listener. The same passage is shown on your phone too.")
                    .font(.system(size: 18)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var recordCard: some View {
        card(title: "Record with the remote or AirPods", icon: "mic.fill") {
            VStack(alignment: .leading, spacing: 14) {
                if inputAvailable {
                    HStack(spacing: 18) {
                        Button {
                            toggleRecording()
                        } label: {
                            Label(recorder.isRecording ? "Stop recording" : "Record with the remote",
                                  systemImage: recorder.isRecording ? "stop.circle.fill" : "record.circle")
                        }
                        .buttonStyle(.glassProminent).tint(recorder.isRecording ? .red : Brand.accent)
                        .font(.system(size: 24, weight: .semibold))

                        if recorder.isRecording {
                            Label("Recording…", systemImage: "waveform")
                                .font(.system(size: 20, weight: .medium)).foregroundStyle(Brand.accent)
                        }
                    }
                    Text("Hold the Siri Remote close (or use connected AirPods), read the passage above naturally for about 10–30 seconds, then stop. We’ll start creating the voice automatically. Input: ready.")
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let e = recorder.lastError {
                        Text(e).font(.system(size: 18)).foregroundStyle(.secondary)
                    }
                } else {
                    // No usable input route right now — explain honestly and point at the phone path.
                    // The Siri Remote mic may not be exposed as an input on every Apple TV / tvOS SDK;
                    // AirPods are the reliable on-TV path, and the phone upload always works.
                    Label("No microphone is available right now.", systemImage: "mic.slash.fill")
                        .font(.system(size: 22, weight: .semibold)).foregroundStyle(.primary)
                    Text("The Apple TV has no built-in mic. Connect AirPods to record here — or use the address above to record on your phone, which works on any Apple TV. (The Siri Remote mic isn’t exposed for recording on every Apple TV.)")
                        .font(.system(size: 19)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Shown the moment a sample arrives. Makes arrival OBVIOUS (big checkmark + "Sample received"),
    /// reflects the auto-enroll happening in the background, and offers preview. The "Create cloned
    /// voice" button is only a RETRY path, surfaced when auto-enroll has errored (not while it's
    /// already running) so the user is never asked to press it in the normal flow.
    private var enrollCard: some View {
        card(title: enrolling ? "Creating your voice…" : (error == nil ? "Sample received" : "Try again"),
             icon: enrolling ? "waveform.badge.plus" : (error == nil ? "checkmark.circle.fill" : "arrow.clockwise.circle")) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 16) {
                    Label(arrivalHeadline, systemImage: enrolling ? "waveform" : "checkmark.seal.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(error == nil ? Brand.accent : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        if let s = pendingSample { player.isPlaying ? player.stop() : { _ = player.play(s) }() }
                    } label: {
                        Label(player.isPlaying ? "Stop" : "Preview", systemImage: player.isPlaying ? "stop.fill" : "play.fill")
                    }
                    .buttonStyle(.bordered).tint(Brand.accent)
                    .font(.system(size: 20, weight: .semibold))
                }
                if let status {
                    Label(status, systemImage: enrolling ? "hourglass" : "info.circle")
                        .font(.system(size: 19)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Retry button — only when not actively enrolling AND a previous attempt failed.
                if !enrolling, error != nil {
                    Button {
                        enroll()
                    } label: {
                        Label("Create cloned voice", systemImage: "waveform.badge.plus")
                    }
                    .buttonStyle(.glassProminent).tint(Brand.accent)
                    .font(.system(size: 24, weight: .semibold))
                    .disabled(!canEnroll)
                }
            }
        }
    }

    /// One-line headline for the arrival card, depending on whether enrollment is running.
    private var arrivalHeadline: String {
        if enrolling { return "Creating your cloned voice in the background…" }
        if error != nil { return "Your sample is ready — tap to create the voice again." }
        return "Sample received from \(pendingSource)."
    }

    private func successCard(_ voice: Voice) -> some View {
        card(title: "Voice created", icon: "checkmark.circle.fill") {
            VStack(alignment: .leading, spacing: 10) {
                Text("“\(voice.name)” is ready in your voices list.")
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(.primary)
                Text("Provider voice id: \(voice.providerVoiceId)")
                    .font(.system(size: 18, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                Text("It synthesizes on \(voice.model ?? DashScopeClient.defaultVCTargetModel).")
                    .font(.system(size: 18)).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: actions

    private func toggleRecording() {
        error = nil
        if recorder.isRecording {
            recorder.stop()
            // Give the file a moment to finalize (delegate sets recordedURL), then adopt it and
            // auto-enroll — same as a sample arriving over Wi-Fi.
            Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let data = recorder.recordedData() {
                    sampleArrived(data, from: "recording")
                } else {
                    error = recorder.lastError ?? "Couldn’t read the recording."
                }
            }
        } else {
            Task {
                let granted = await recorder.requestPermission()
                guard granted else {
                    error = "Microphone permission is needed to record. You can also open the address above to record on your phone."
                    return
                }
                if !recorder.start() { error = recorder.lastError }
            }
        }
    }

    /// A sample has arrived (phone upload, phone/browser record, or a local recording finished).
    /// Make it obvious, stash it, and AUTO-ENROLL in the background — the user shouldn't have to
    /// press anything. Ignores a second arrival once we already have one (so a late duplicate upload
    /// can't restart things).
    private func sampleArrived(_ data: Data, from source: String) {
        guard pendingSample == nil else { return }
        pendingSample = data
        pendingSource = source
        error = nil
        enroll()                 // fire-and-forget; guarded against double-enroll inside
    }

    /// Auto-generate a sensible default voice name when the field is empty ("My voice", then
    /// "My voice 2", "My voice 3", …) — deduped (case-insensitively) against existing voice names so
    /// auto-enroll never collides. The user can rename later from the voices list.
    private func defaultVoiceName() -> String {
        let existing = Set(voices.voices.map { $0.name.lowercased() })
        let base = "My voice"
        if !existing.contains(base.lowercased()) { return base }
        var n = 2
        while existing.contains("\(base) \(n)".lowercased()) { n += 1 }
        return "\(base) \(n)"
    }

    private func enroll() {
        guard let sample = pendingSample else { return }
        // Hard guard against a double-enroll: if one is already in flight (or we've already kicked it
        // off for this sample), do nothing. Cleared when the attempt finishes.
        guard !enrollStarted else { return }
        // Use the typed name if present; otherwise auto-generate one so auto-enroll never blocks on a
        // missing name.
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = typed.isEmpty ? defaultVoiceName() : typed

        enrollStarted = true
        error = nil
        enrolling = true
        status = "Uploading your sample to DashScope and creating the voice…"
        Task {
            // Watchdog: enrollment is a single POST (the client itself caps at ~120s with backoff). If
            // we somehow pass well beyond that still "enrolling", surface a clear, retryable error and
            // re-enable the controls so the UI can never get stuck spinning forever.
            let watchdog = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000_000)   // 150s
                if enrolling {
                    enrolling = false
                    enrollStarted = false
                    status = nil
                    error = "Creating the voice is taking too long. Check your connection and try again."
                }
            }
            defer { watchdog.cancel() }
            do {
                let client = DashScopeClient(store: apiKeys)
                let voiceId = try await client.enrollVoice(wavData: sample, preferredName: finalName)
                // Already timed out / superseded by the watchdog → don't also report success.
                guard enrolling else { return }
                // Save as a cloned voice, recording the VC model it's valid against (mirrors
                // cloud_voices.py persisting voice_id + model), and cache the reference WAV as its
                // sample so it can be previewed and later re-exported.
                let voice = Voice(name: finalName, kind: .cloned, providerVoiceId: voiceId,
                                  model: DashScopeClient.defaultVCTargetModel,
                                  designPrompt: "Cloned from a user-provided voice sample.")
                voices.add(voice)
                voices.saveSample(sample, for: voice.id)
                enrolling = false
                status = nil
                done = voice
                // The new voice is now in VoiceStore (so it shows in the voices list). Auto-dismiss so
                // the user is never left on a "frozen" clone screen.
                dismiss()
            } catch {
                enrolling = false
                enrollStarted = false          // allow a manual retry
                status = nil
                self.error = (error as? DashScopeClient.DashScopeError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    private func card<Content: View>(title: LocalizedStringKey, icon: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: icon)
                .font(.system(size: 26, weight: .semibold)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            content()
        }
        .padding(.horizontal, 30).padding(.vertical, 22)
        .background(scheme.panelFill, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
    }
}
