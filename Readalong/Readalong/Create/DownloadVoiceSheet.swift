import SwiftUI

// MARK: - Download a voice

/// Export a voice for re-creation elsewhere. The bundle is the **sample WAV** + a small
/// **notes/manifest JSON** (the design prompt/notes, the provider voice id, the synthesis model,
/// the kind, the name). It's served over the LAN `UploadServer` (download mode) so the user opens
/// the shown address (or scans the QR) on a phone/computer and grabs the files — which can then be
/// re-cloned on another machine with the Python client or another Readalong install.
///
/// For a cloned voice, the portable artifact is the **reference sample WAV** (re-enroll it to
/// reproduce the clone) plus the recorded voice id; for a designed voice it's the **design
/// prompt** + base voice. Both are captured in the manifest.
struct DownloadVoiceSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let voice: Voice

    @State private var server = UploadServer()
    @State private var hasSample = false

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 26) {
                SheetHeader(title: "Download “\(voice.name)”",
                            subtitle: "Grab this voice's sample and notes to re-create it elsewhere.")

                HStack(alignment: .top, spacing: 56) {
                    VStack(alignment: .leading, spacing: 18) {
                        step("1", "On a phone or computer on the same Wi-Fi, open the address (or scan the code).")
                        step("2", "Download the files: the voice sample\(hasSample ? "" : " (if one was saved)") and its notes JSON.")
                        step("3", "Re-clone the sample, or reuse the notes/voice id, on another machine.")

                        if let url = server.urlString {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("OPEN ON YOUR DEVICE").font(.system(size: 18, weight: .bold)).tracking(1.5)
                                    .foregroundStyle(.secondary)
                                Text(url)
                                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Brand.accent)
                            }
                            .padding(.top, 8)
                        }

                        // What's in the bundle (so the user knows what they're getting).
                        VStack(alignment: .leading, spacing: 6) {
                            Label(hasSample ? "Includes a voice sample (WAV)" : "No saved sample — play this voice once to capture one, then download",
                                  systemImage: hasSample ? "waveform" : "exclamationmark.triangle.fill")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(hasSample ? Brand.accent : Color(hex: 0xFFD479))
                            Label("Provider voice id: \(voice.providerVoiceId)", systemImage: "number")
                                .font(.system(size: 18, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(.top, 6)
                        .fixedSize(horizontal: false, vertical: true)

                        Label(server.status, systemImage: "wifi")
                            .font(.system(size: 18)).foregroundStyle(.secondary)
                            .padding(.top, 2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    if let url = server.urlString, let qr = QRImage.make(url) {
                        qr.resizable().frame(width: 300, height: 300)
                            .padding(20).background(.white).clipShape(.rect(cornerRadius: 26))
                            .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
                    }
                }

                Spacer()
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(.glassProminent).tint(Brand.accent)
                        .font(.system(size: 28, weight: .semibold))
                }
            }
            .padding(70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onExitCommand { dismiss() }
        .onAppear { startExport() }
        .onDisappear { server.stop() }
    }

    private func step(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Text(n).font(.system(size: 22, weight: .bold)).foregroundStyle(Brand.onAccent)
                .frame(width: 38, height: 38).background(Brand.accent, in: .circle)
            Text(text).font(.system(size: 22)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 600, alignment: .leading)
        }
    }

    /// Build the export payload and start the LAN server in download mode.
    private func startExport() {
        var files: [String: Data] = [:]

        // Notes/manifest JSON — everything needed to re-create the voice (matches the spirit of the
        // Python cloud-voices store: name → {voice_id, model, ...}, plus the design prompt).
        let manifest: [String: Any] = [
            "schema": "readalong-voice-export/1",
            "name": voice.name,
            "kind": voice.kind.rawValue,
            "provider_voice_id": voice.providerVoiceId,
            "model": voice.model ?? "",
            "design_prompt": voice.designPrompt ?? "",
            "exported": ISO8601DateFormatter().string(from: Date()),
            "note": "Re-clone the sample WAV to reproduce a cloned voice, or reuse design_prompt + provider_voice_id for a designed voice.",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) {
            files["\(safeName).voice.json"] = data
        }

        // The sample WAV, if one was saved for this voice.
        if let url = voice.sampleURL, let wav = try? Data(contentsOf: url) {
            files["\(safeName).sample.wav"] = wav
            hasSample = true
        } else {
            hasSample = false
        }

        server.startDownloadMode(title: voice.name, files: files)
    }

    /// A filesystem-friendly version of the voice name for the download file names.
    private var safeName: String {
        let allowed = CharacterSet.alphanumerics
        let mapped = voice.name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let s = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? "voice" : s
    }
}
