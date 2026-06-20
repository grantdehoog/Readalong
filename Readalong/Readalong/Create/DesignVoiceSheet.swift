import SwiftUI

// MARK: - Design a voice

/// Create a new "designed" voice.
///
/// What "design" maps to on this account: DashScope exposes named preset voices and voice *cloning*,
/// but **no text-to-voice-design endpoint** that mints a brand-new timbre from a description. What it
/// DOES support is **style control** via `input.instructions` on the instruct model
/// (`qwen3-tts-instruct-flash`) — a natural-language delivery directive (pace, depth, mood) that
/// genuinely changes how a built-in voice reads. (The default `qwen3-tts-flash` ignores
/// `instructions`, which is why earlier "designed" voices sounded identical to the plain preset.)
///
/// So a designed voice here = **a base preset voice (the timbre) + a style instruction (the delivery)**,
/// synthesized on the instruct model so the style is audible. The style is stored on the voice as
/// `instructions`, so a designed voice auditions — and narrates a book — in its style. Presets pick a
/// real instruction string; the custom path turns the user's own text into the instruction.
struct DesignVoiceSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(ApiKeyStore.self) private var apiKeys
    @Environment(VoiceStore.self) private var voices

    /// Default style presets. Each pairs a friendly label, a base DashScope voice whose timbre suits
    /// the style, a short `tone` summary (shown in the voices list), and — crucially — the real
    /// `instruction` string sent as `input.instructions` to the instruct model. These directives are
    /// what make the style audible; they're phrased as direct delivery instructions (pace + depth +
    /// mood) because that's what the model acts on.
    private struct DesignPreset: Identifiable {
        let id: String
        let title: String
        let baseVoice: String
        let tone: String
        let instruction: String
    }
    private static let presets: [DesignPreset] = [
        .init(id: "documentary", title: "Deep documentary narrator", baseVoice: "Neil",
              tone: "Deep, authoritative documentary",
              instruction: "Speak slowly and deliberately in a deep, resonant, authoritative documentary-narrator voice."),
        .init(id: "bedtime", title: "Warm bedtime story", baseVoice: "Serena",
              tone: "Soft, slow, soothing",
              instruction: "Speak very softly and gently, slow and soothing, like reading a child a bedtime story."),
        .init(id: "energetic", title: "Bright & energetic", baseVoice: "Cherry",
              tone: "Quick, bright, upbeat",
              instruction: "Speak quickly and brightly with lively, upbeat, energetic enthusiasm."),
        .init(id: "meditative", title: "Calm & meditative", baseVoice: "Serena",
              tone: "Calm, slow, grounded",
              instruction: "Speak in a calm, slow, grounded voice with gentle, meditative pacing and long, even breaths."),
        // Base MUST be a voice the instruct model supports (see `baseVoices`). Vincent (deep, raspy,
        // cinematic) carries the drama; Ryan — the obvious pick — is FLASH-ONLY and 400s on the
        // instruct model ("Voice 'Ryan' is not supported"), so it can't be a base here.
        .init(id: "dramatic", title: "Dramatic & theatrical", baseVoice: "Vincent",
              tone: "Expressive, theatrical",
              instruction: "Speak with dramatic, theatrical expression — bold dynamics, vivid emphasis, and a storyteller's flair."),
        .init(id: "literary", title: "Warm literary narrator", baseVoice: "Ethan",
              tone: "Warm, measured, even",
              instruction: "Speak in a warm, measured, even tone with calm authority, the way a seasoned narrator reads long-form fiction."),
    ]

    /// Built-in voices the user can apply a style on top of (the timbre). A short, curated subset of
    /// the presets so the picker stays simple; default is Ethan (a neutral, warm narrator) or the
    /// selected style preset's recommended base.
    private struct BaseVoiceOption: Identifiable {
        let id: String          // the DashScope voice id (== provider voice id)
        let blurb: String
    }
    /// CRITICAL: every base voice here MUST be one the **instruct model** supports, because a designed
    /// voice always synthesizes on `qwen3-tts-instruct-flash` (that's the model that honors the style
    /// `instructions`). The instruct model accepts only a SUBSET of the flash voices — Ryan, Jennifer,
    /// Aiden and Katerina are FLASH-ONLY and return HTTP 400 "Voice '…' is not supported" on instruct,
    /// which was the "creating a custom voice doesn't work" bug. The six below are all confirmed
    /// instruct-capable English narrators.
    private static let baseVoices: [BaseVoiceOption] = [
        .init(id: "Ethan",   blurb: "Warm male"),
        .init(id: "Neil",    blurb: "Clear, news-anchor male"),
        .init(id: "Vincent", blurb: "Deep, cinematic male"),
        .init(id: "Maia",    blurb: "Intelligent female"),
        .init(id: "Cherry",  blurb: "Bright female"),
        .init(id: "Serena",  blurb: "Gentle female"),
    ]

    @State private var name = ""
    @State private var selectedPresetId: String?
    @State private var customPrompt = ""
    @State private var useCustom = false
    /// The base voice (timbre) the style is applied to. nil = follow the selected preset's
    /// recommended base (or the default voice); set once the user explicitly picks one.
    @State private var baseVoiceOverride: String?

    @State private var player = VoiceSamplePlayer()
    @State private var testing = false
    @State private var lastTestWav: Data?
    @State private var error: String?

    /// The base voice (timbre) the current choices resolve to. An explicit user pick wins; otherwise
    /// follow the selected preset's recommended base; otherwise the app default voice.
    private var baseVoice: String {
        if let override = baseVoiceOverride { return override }
        if let id = selectedPresetId, let p = Self.presets.first(where: { $0.id == id }) {
            return p.baseVoice
        }
        return apiKeys.defaultVoiceId
    }
    /// The style INSTRUCTION the current choices resolve to (sent as `input.instructions`). Custom
    /// path uses the user's typed directive; a preset uses its real instruction string.
    private var effectiveInstruction: String {
        if useCustom { return customPrompt.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let id = selectedPresetId, let p = Self.presets.first(where: { $0.id == id }) { return p.instruction }
        return ""
    }
    /// A short tone summary stored on the voice (and shown in the list). Presets carry a curated one;
    /// the custom path derives a tidy first-line/clipped summary from the user's directive.
    private var effectiveTone: String {
        if !useCustom, let id = selectedPresetId, let p = Self.presets.first(where: { $0.id == id }) {
            return p.tone
        }
        let directive = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.toneSummary(from: directive)
    }
    private static let testPhrase = "Once upon a time, in a quiet little town, a story was waiting to be read."

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !effectiveInstruction.isEmpty
    }

    /// Condense a free-form directive into a short tone label for the list (first sentence, trimmed
    /// of a leading "Speak …" lead-in, capped). Best-effort and purely cosmetic.
    private static func toneSummary(from directive: String) -> String {
        var s = directive
        if let dot = s.firstIndex(where: { $0 == "." || $0 == "!" }) { s = String(s[..<dot]) }
        let lower = s.lowercased()
        for lead in ["speak in a ", "speak very ", "speak slowly and ", "speak quickly and ", "speak with ", "speak "] where lower.hasPrefix(lead) {
            s = String(s.dropFirst(lead.count)); break
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "Custom style" }
        let capped = s.count > 48 ? String(s.prefix(48)) + "…" : s
        return capped.prefix(1).uppercased() + capped.dropFirst()
    }

    var body: some View {
        ZStack {
            BackgroundBlooms()
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    SheetHeader(title: "Design a voice",
                                subtitle: "Pick a style (or describe your own), name it, and hear a test line before saving.")

                    // Name
                    card(title: "Name", icon: "textformat") {
                        SecureishField(placeholder: "e.g. Bedtime narrator", text: $name)
                    }

                    // Style presets
                    card(title: "Style", icon: "wand.and.stars") {
                        VStack(alignment: .leading, spacing: 14) {
                            FlowChips(items: Self.presets,
                                      isSelected: { !useCustom && $0.id == selectedPresetId }) { p in
                                useCustom = false
                                selectedPresetId = p.id
                                baseVoiceOverride = nil   // adopt the preset's recommended base
                                lastTestWav = nil
                            } label: { NSLocalizedString($0.title, comment: "Designed-voice style preset name") }

                            // Custom prompt path.
                            SelectableChip(text: String(localized: "Describe my own…"), selected: useCustom) {
                                useCustom = true
                                lastTestWav = nil
                            }
                            if useCustom {
                                VStack(alignment: .leading, spacing: 10) {
                                    TextField("How should it speak? e.g. slow, deep, soothing",
                                              text: $customPrompt, axis: .vertical)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 22))
                                        .lineLimit(3...6)
                                        .padding(18)
                                        .background(scheme.controlFill, in: .rect(cornerRadius: 18))
                                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(scheme.hairline, lineWidth: 1))
                                        .onChange(of: customPrompt) { _, _ in lastTestWav = nil }
                                    Text("Tip: phrase it as a direction — “Speak slowly in a deep, resonant voice.” Type with the on-screen keyboard, or pair your phone's keyboard.")
                                        .font(.system(size: 18)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    // Base voice (the timbre the style is applied to).
                    card(title: "Base voice", icon: "person.wave.2.fill") {
                        VStack(alignment: .leading, spacing: 12) {
                            FlowChips(items: Self.baseVoices,
                                      isSelected: { $0.id == baseVoice }) { v in
                                baseVoiceOverride = v.id
                                lastTestWav = nil
                            } label: { "\($0.id) · \($0.blurb)" }
                            Text("The built-in voice that carries the timbre. Your style is applied on top of it.")
                                .font(.system(size: 18)).foregroundStyle(.secondary)
                        }
                    }

                    // What "designed" means here (honest note).
                    card(title: "How this works", icon: "info.circle") {
                        Text("Your style is sent as a delivery instruction to a style-aware model (\(DashScopeClient.instructTTSModel)) on top of the \(baseVoice) voice — so it really sounds slower, deeper, softer, and so on. The instruction travels with the voice, so it narrates books in this style too.")
                            .font(.system(size: 20)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // Test + save
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 18) {
                            Button {
                                testSynth()
                            } label: {
                                Label(testing ? "Synthesizing…" : (player.isPlaying ? "Stop" : "Hear a test line"),
                                      systemImage: testing ? "hourglass" : (player.isPlaying ? "stop.fill" : "play.fill"))
                            }
                            .buttonStyle(.glassProminent).tint(Brand.accent)
                            .font(.system(size: 24, weight: .semibold))
                            .disabled(testing || effectiveInstruction.isEmpty)

                            // Styled synth uses the instruct model, which bills a bit more — show the
                            // estimate with the small style upcharge so the cost reads honestly.
                            Text(CostEstimator.styledTTSEstimateString(numChars: Self.testPhrase.count))
                                .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary)
                        }
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 20)).foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .focusSection()

                    // Final action row — at the END of the content, NOT a floating bar, so it can
                    // never overlap the cards above (the user's rule: Cancel goes at the very end).
                    HStack(spacing: 18) {
                        Spacer(minLength: 0)
                        Button("Cancel") { dismiss() }
                            .buttonStyle(.bordered).tint(Brand.accent)
                            .font(.system(size: 26, weight: .semibold))
                        Button { save() } label: { Label("Save voice", systemImage: "checkmark") }
                            .buttonStyle(.glassProminent).tint(Brand.accent)
                            .font(.system(size: 26, weight: .semibold))
                            .disabled(!canSave)
                    }
                    .padding(.top, 8)
                    .focusSection()
                }
                .frame(maxWidth: 1100, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Layout.edgeH).padding(.top, 44).padding(.bottom, 40)
            }
        }
        .onExitCommand { dismiss() }
    }

    private func card<Content: View>(title: LocalizedStringKey, icon: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: icon)
                .font(.system(size: 26, weight: .semibold)).foregroundStyle(.primary)
            content()
        }
        .padding(.horizontal, 30).padding(.vertical, 22)
        .background(scheme.panelFill, in: .rect(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(scheme.hairline, lineWidth: 1))
        .focusSection()
    }

    private func testSynth() {
        if player.isPlaying { player.stop(); return }
        if let wav = lastTestWav { player.play(wav); return }   // replay the cached test for free
        error = nil
        testing = true
        Task {
            do {
                let client = DashScopeClient(store: apiKeys)
                // The base voice carries the timbre; the style is sent as `instructions`, which
                // routes the synth to the instruct model so the user actually HEARS the style
                // (deep/soft/energetic …) before saving. VERIFY ON DEVICE.
                let wav = try await client.synthesize(text: Self.testPhrase, voice: baseVoice,
                                                      instructions: effectiveInstruction)
                lastTestWav = wav
                testing = false
                player.play(wav)
            } catch {
                testing = false
                self.error = (error as? DashScopeClient.DashScopeError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let instruction = effectiveInstruction
        guard !trimmed.isEmpty, !instruction.isEmpty else { return }
        // A designed voice stores the base voice (timbre), the style instruction, and pins the
        // instruct model so an audition / book render synthesizes WITH the style. `designPrompt`
        // keeps the human-facing notes (same text); `tone` is the short summary shown in the list.
        let voice = Voice(name: trimmed, kind: .designed, providerVoiceId: baseVoice,
                          model: DashScopeClient.instructTTSModel,
                          designPrompt: instruction, instructions: instruction,
                          tone: effectiveTone)
        voices.add(voice)
        // If we already synthesized a test line, cache it as the voice's sample so it has an
        // instant, free preview (saveSample records the file name on the stored voice).
        if let wav = lastTestWav { voices.saveSample(wav, for: voice.id) }
        dismiss()
    }
}

// MARK: - Rename a voice

/// Rename a voice via the on-screen keyboard. Small focused sheet, Back to cancel.
struct RenameVoiceSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(VoiceStore.self) private var voices
    let voice: Voice
    @State private var name = ""

    var body: some View {
        ZStack {
            BackgroundBlooms()
            VStack(alignment: .leading, spacing: 26) {
                SheetHeader(title: "Rename voice", subtitle: "Give “\(voice.name)” a new name.")
                SecureishField(placeholder: "Voice name", text: $name)
                Spacer()
                HStack(spacing: 18) {
                    Spacer()
                    Button("Cancel") { dismiss() }
                        .buttonStyle(.bordered).tint(Brand.accent)
                        .font(.system(size: 26, weight: .semibold))
                    Button {
                        voices.rename(id: voice.id, to: name)
                        dismiss()
                    } label: { Label("Save", systemImage: "checkmark") }
                        .buttonStyle(.glassProminent).tint(Brand.accent)
                        .font(.system(size: 26, weight: .semibold))
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, Layout.edgeH).padding(.top, 50).padding(.bottom, 40)
        }
        .onExitCommand { dismiss() }
        .onAppear { name = voice.name }
    }
}
