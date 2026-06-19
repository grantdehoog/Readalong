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
/// the read-aloud script, the record-on-TV path, status, and the enroll button. A fixed bottom
/// `Cancel/Done` button floats over the scroll; the scroll content reserves `bottomReserve` points of
/// bottom padding so its cards can never slide under that button (tvOS safe area ~60pt is added on top
/// of that by the system). See `bottomReserve` for the geometry.
struct CloneVoiceSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(ApiKeyStore.self) private var apiKeys
    @Environment(VoiceStore.self) private var voices

    @State private var name = ""
    @State private var server = UploadServer()
    @State private var recorder = VoiceRecorder()
    @State private var player = VoiceSamplePlayer()

    /// A pending sample to enroll (from record or upload), so the user can name it then confirm.
    @State private var pendingSample: Data?
    @State private var pendingSource = ""        // "recording" or "upload" (for copy)
    @State private var enrolling = false
    @State private var status: String?
    @State private var done: Voice?
    @State private var error: String?

    private var inputAvailable: Bool { VoiceRecorder.inputAvailable }
    private var canEnroll: Bool {
        pendingSample != nil && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !enrolling
    }

    /// The exact passage we ask the user to read. Shown identically on the phone page (so what they
    /// read matches what they see here). Deliberately varied — calm narration, a question with feeling,
    /// a confident line, and a number — so the clone captures range, not a monotone.
    static let sampleScript = """
    The harbor was quiet that morning — grey, still, and waiting.
    “Are you sure about this?” she asked, half laughing, half afraid.
    He looked out at the water for a long moment. “I’ve never been more sure of anything in my life.”
    There were three boats left at the dock, and exactly one chance to make it right.
    """

    /// Bottom padding reserved at the end of the scroll content so the floating `Cancel/Done` button
    /// (pinned to the bottom) never overlaps the last card. The button is ~88pt tall (26pt semibold
    /// glass-prominent) and sits `Layout.edgeV` (60pt) above the safe-area bottom, so reserving
    /// 60 + 88 + 28 breathing room keeps clear space between the final card and the button.
    private let bottomReserve: CGFloat = Layout.edgeV + 88 + 28

    var body: some View {
        ZStack(alignment: .bottom) {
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
                            WarningNote("Clone quality depends on a clean sample: record somewhere quiet, single speaker, no music. WAV, mono, 24 kHz or higher works best.")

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
                    }
                    .frame(maxWidth: 1100, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Layout.edgeH)
                    .padding(.top, 8)
                    .padding(.bottom, bottomReserve)   // keep the last card clear of the Done button
                }
            }

            // FIXED bottom action. Right-aligned, sitting Layout.edgeV above the safe-area bottom.
            // The HStack is stretched full-width (maxWidth:.infinity) so the leading Spacer actually
            // pushes the button to the trailing edge inside the ZStack (a bare HStack would hug its
            // content and center it). The scroll reserves bottomReserve so content never collides here.
            HStack {
                Spacer()
                Button(done != nil ? "Done" : "Cancel") { dismiss() }
                    .buttonStyle(.glassProminent).tint(Brand.accent)
                    .font(.system(size: 26, weight: .semibold))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, Layout.edgeH)
            .padding(.bottom, Layout.edgeV)
        }
        .onExitCommand { dismiss() }
        .onAppear { server.startVoiceSampleMode() }
        .onDisappear { server.stop(); recorder.stop(); player.stop() }
        // A WAV arriving over Wi-Fi (uploaded or recorded on the phone) becomes the pending sample.
        .onChange(of: server.receivedVoiceSample) { _, data in
            if let data { pendingSample = data; pendingSource = "upload"; error = nil }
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
        card(title: "Record here with a microphone", icon: "mic.fill") {
            VStack(alignment: .leading, spacing: 14) {
                if inputAvailable {
                    HStack(spacing: 18) {
                        Button {
                            toggleRecording()
                        } label: {
                            Label(recorder.isRecording ? "Stop recording" : "Start recording",
                                  systemImage: recorder.isRecording ? "stop.circle.fill" : "record.circle")
                        }
                        .buttonStyle(.glassProminent).tint(recorder.isRecording ? .red : Brand.accent)
                        .font(.system(size: 24, weight: .semibold))

                        if recorder.isRecording {
                            Label("Recording…", systemImage: "waveform")
                                .font(.system(size: 20, weight: .medium)).foregroundStyle(Brand.accent)
                        }
                    }
                    Text("Read the passage above, naturally, for about 10–30 seconds, then stop. Connected input: ready.")
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let e = recorder.lastError {
                        Text(e).font(.system(size: 18)).foregroundStyle(.secondary)
                    }
                } else {
                    // No usable input — explain honestly and point at the phone path above.
                    Label("No microphone is available on this Apple TV.", systemImage: "mic.slash.fill")
                        .font(.system(size: 22, weight: .semibold)).foregroundStyle(.primary)
                    Text("The Apple TV has no built-in mic, and the Siri Remote’s mic can’t be used by apps. Connect AirPods to record here — or use the address above to record on your phone, which works on any Apple TV.")
                        .font(.system(size: 19)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var enrollCard: some View {
        card(title: "Ready to clone", icon: "checkmark.seal.fill") {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 16) {
                    Label("Sample captured from \(pendingSource).", systemImage: "waveform")
                        .font(.system(size: 20, weight: .medium)).foregroundStyle(.primary)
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
                Button {
                    enroll()
                } label: {
                    Label(enrolling ? "Creating voice…" : "Create cloned voice",
                          systemImage: enrolling ? "hourglass" : "waveform.badge.plus")
                }
                .buttonStyle(.glassProminent).tint(Brand.accent)
                .font(.system(size: 24, weight: .semibold))
                .disabled(!canEnroll)
            }
        }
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
            // Give the file a moment to finalize (delegate sets recordedURL), then adopt it.
            Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let data = recorder.recordedData() {
                    pendingSample = data
                    pendingSource = "recording"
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

    private func enroll() {
        guard let sample = pendingSample else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        error = nil
        enrolling = true
        status = "Uploading your sample to DashScope and enrolling the voice…"
        Task {
            do {
                let client = DashScopeClient(store: apiKeys)
                let voiceId = try await client.enrollVoice(wavData: sample, preferredName: trimmed)
                // Save as a cloned voice, recording the VC model it's valid against (mirrors
                // cloud_voices.py persisting voice_id + model), and cache the reference WAV as its
                // sample so it can be previewed and later re-exported.
                let voice = Voice(name: trimmed, kind: .cloned, providerVoiceId: voiceId,
                                  model: DashScopeClient.defaultVCTargetModel,
                                  designPrompt: "Cloned from a user-provided voice sample.")
                voices.add(voice)
                voices.saveSample(sample, for: voice.id)
                enrolling = false
                status = nil
                done = voice
            } catch {
                enrolling = false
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
