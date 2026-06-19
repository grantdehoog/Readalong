import Foundation
import Observation

/// How a voice came to be. Drives the badge shown in the list and what an export/re-clone
/// needs (a cloned voice id is the portable artifact; a preset is just a built-in name).
enum VoiceKind: String, Codable, CaseIterable {
    case preset     // a built-in DashScope named voice (Ethan, Cherry, …)
    case designed   // a preset voice + a saved design prompt/notes (see note in CreateView)
    case cloned     // a user-enrolled voice (a qwen3-tts-vc-* voice id)

    var label: String {
        switch self {
        case .preset:   return String(localized: "Preset")
        case .designed: return String(localized: "Designed")
        case .cloned:   return String(localized: "Cloned")
        }
    }

    /// SF Symbol used as the kind badge in the voices list.
    var symbol: String {
        switch self {
        case .preset:   return "person.wave.2.fill"
        case .designed: return "wand.and.stars"
        case .cloned:   return "waveform.badge.mic"
        }
    }
}

/// One voice the user can narrate with.
///
/// `providerVoiceId` is what we actually pass to DashScope as the TTS `voice`:
///   * preset   → the built-in name (e.g. "Ethan")
///   * designed → the chosen base preset name (see CreateView: true text-to-voice-design is
///                not exposed on this account, so a "designed" voice = a base preset + the
///                saved `designPrompt`/notes; this is documented, not faked)
///   * cloned   → the enrolled voice id returned by `enrollVoice` (a `qwen-tts-vc-*` id)
///
/// `model` records the synthesis model the id is valid against (cloned voices are only valid on
/// the `qwen3-tts-vc-*` model they were enrolled with — mirrors cloud_voices.py). `sampleFile`
/// is the *file name* (not full path) of a saved WAV of this voice speaking, living in
/// `VoiceStore.samplesDir`; storing the basename keeps the JSON portable if the container path
/// changes. Phase B re-uses `providerVoiceId` + `model` to synthesize a book in this voice.
struct Voice: Identifiable, Codable, Hashable {
    let id: String                 // stable UUID string
    var name: String               // user-given display name
    var kind: VoiceKind
    var providerVoiceId: String    // preset name OR cloned voice id
    var model: String?             // synthesis model for `providerVoiceId` (cloned voices)
    var designPrompt: String?      // the design prompt/notes (designed voices); also export payload
    // The style DIRECTIVE a designed voice synthesizes with (e.g. "Speak slowly in a deep, resonant
    // documentary-narrator voice"). Sent as `input.instructions` against the instruct model so the
    // style is actually audible — the fix for "designing a voice did nothing". Optional + decoded
    // with `decodeIfPresent`, defaulting nil, so presets/cloned voices and voices persisted before
    // this field existed still decode cleanly. Distinct from `designPrompt`: the prompt is the
    // human-facing notes, `instructions` is what the model receives (they're the same text today).
    var instructions: String?      // style directive for the instruct model (designed voices)
    var sampleFile: String?        // basename of the saved sample WAV in samplesDir
    // Accurate, human-readable descriptors for the built-in presets, taken from Alibaba's official
    // qwen3-tts voice list (NOT invented — the old presets had wrong labels users noticed). Shown in
    // the row as "Female · Gentle & soothing". Optional + decoded with `decodeIfPresent`, defaulting
    // to nil, so voices persisted before these fields existed (and designed/cloned voices, which
    // carry no descriptor) still decode cleanly.
    var gender: String?            // "Female" / "Male" for presets; nil otherwise
    var tone: String?              // short accurate tone, e.g. "Gentle & soothing"
    var createdAt: Date

    init(id: String = UUID().uuidString, name: String, kind: VoiceKind,
         providerVoiceId: String, model: String? = nil, designPrompt: String? = nil,
         instructions: String? = nil, sampleFile: String? = nil,
         gender: String? = nil, tone: String? = nil, createdAt: Date = Date()) {
        self.id = id; self.name = name; self.kind = kind
        self.providerVoiceId = providerVoiceId; self.model = model
        self.designPrompt = designPrompt; self.instructions = instructions
        self.sampleFile = sampleFile
        self.gender = gender; self.tone = tone; self.createdAt = createdAt
    }

    /// Full URL to the saved sample WAV, if one exists on disk.
    var sampleURL: URL? {
        guard let sampleFile else { return nil }
        let url = VoiceStore.samplesDir.appendingPathComponent(sampleFile)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// URL of the BUNDLED audition sample shipped with the app for a preset voice, or nil.
    ///
    /// Presets are the eight curated built-in DashScope voices; we ship a tiny real render of each
    /// (`Resources/VoiceSamples/preset-<lowercased providerVoiceId>.wav` — e.g. "Jennifer" →
    /// `preset-jennifer.wav`) so tapping a preset auditions INSTANTLY, offline, and free — no
    /// `DashScopeClient` call, works with or without a key configured. Bundled resources are
    /// flattened into the .app, so the lookup is by base name only (the `Resources/VoiceSamples`
    /// subfolder doesn't matter). Returns nil for non-presets, or if the file is somehow absent at
    /// runtime, so the caller can fall back gracefully (never crashes).
    var bundledSampleURL: URL? {
        guard kind == .preset else { return nil }
        let name = "preset-\(providerVoiceId.lowercased())"
        return Bundle.main.url(forResource: name, withExtension: "wav")
    }
}

/// Persists the user's voices as JSON (in `UserDefaults`) and their sample WAVs (in Caches),
/// seeds the built-in presets, and offers CRUD + a `didChange` notification — modelled on the
/// app's `CoverStore`. This is the Swift counterpart to the Python `cloud_voices.py` registry,
/// extended with presets, design prompts, and sample audio so the Voice Lab can render a full
/// list. Phase B reads this store to pick the narrator voice for a book.
@MainActor
@Observable
final class VoiceStore {
    /// Posted after any mutation so non-observing listeners can refresh (parallels CoverStore).
    static let didChange = Notification.Name("VoiceStore.didChange")

    private static let storeKey = "create.voices.v1"

    /// Bumped whenever `presetSeeds` changes meaningfully. On load, if the persisted marker is older,
    /// we REPLACE all preset-kind voices with the current `presetSeeds` (preserving the user's own
    /// designed/cloned voices) so a stale preset set — e.g. v0's invented-label presets like the old
    /// "Deep"→Vincent (Vincent is actually raspy, not deep) — gets corrected in place on first launch.
    /// v1 = the eight curated, accurately-described English-capable narrators.
    /// v2 = the audiobook-narration set: six instruct-model presets carry an audiobook-narrator
    /// instruction so they read like narrators (not "conversational"), while Jennifer/Ryan stay natural
    /// on the flash model (the instruct model rejects them). Retires Aiden/Katerina; adds Kai/Maia.
    /// v3 = natural set: the instruct model elongates/slows speech ("choppy") on most voices, so only Kai
    /// (a naturally soothing voice) keeps the instruct model + audiobook instruction; the other seven
    /// render natural and smooth on the plain flash model with no instruction.
    /// v4 = description set: every preset renders on the instruct model (`qwen3-tts-instruct-flash`)
    /// with a short voice-DESCRIPTION instruction (e.g. "Warm male storyteller with a smooth, friendly
    /// voice") instead of a pacing/"audiobook narrator" directive. The instruction optimizer is OFF
    /// (`optimize_instructions = false`, see `DashScopeClient.buildSynthBody`) so the description is used
    /// verbatim. This drops the old delivery directives entirely; the per-voice description tilts the
    /// preset's character without the choppy elongation the old pacing prompt caused.
    private static let presetsVersionKey = "create.voices.presetsSeedVersion"
    private static let currentPresetsVersion = 4

    /// Reusable fallback voice DESCRIPTIONs for a *designed* voice that records no instruction of its
    /// own, or any other generic default narrator (these replace the role the old single
    /// `audiobookInstruction` played as a catch-all default). Each is a short natural-language
    /// description sent as `input.instructions` to the instruct model with the optimizer off, so the
    /// words are used as written. The built-in presets carry their OWN per-voice description (see
    /// `presetSeeds`); these two are only the male/female defaults for non-preset cases.
    static let defaultMaleNarratorDescription =
        "Warm male British movie narrator with a deep, resonant voice."
    static let defaultFemaleNarratorDescription =
        "Warm female British narrator with a clear, elegant voice."

    /// The UserDefaults key `ApiKeyStore` persists the default-narrator provider id under (mirrors
    /// `ApiKeyStore.defaultVoiceKey`, which is private there). We read/clear it through `Self.defaults`
    /// during migration so a default narrator that pointed at a now-removed preset (e.g. the old
    /// Chelsie/Vincent) doesn't dangle. In production `Self.defaults` is `.standard` — the same store
    /// `ApiKeyStore` uses — so the two agree; tests inject a scratch suite for isolation.
    private static let defaultNarratorKey = "create.dashscope.defaultVoice"

    /// The eight curated built-in DashScope voices surfaced as ready-to-use presets. Each is an
    /// English-capable narrator from Alibaba's official qwen3-tts voice list, with an ACCURATE gender +
    /// tone. `name == providerVoiceId` (the API `voice`) and a bundled sample ships for each
    /// (`preset-<lowercased id>.wav`). Stable ids so re-seeding never duplicates them. Order here is
    /// the display order in the Voices list.
    ///
    /// Every preset is now `instructed: true` — all eight render on the **instruct model**
    /// (`DashScopeClient.instructTTSModel`) using the per-voice `description` as `input.instructions`,
    /// with the instruction optimizer turned OFF (`optimize_instructions = false`) so DashScope uses the
    /// description's exact words. The `description` is a short natural-language voice DESCRIPTION (e.g.
    /// "Warm male storyteller with a smooth, friendly voice") — NOT a pacing/"read like an audiobook
    /// narrator" delivery directive (those caused the instruct model's choppy elongation and have been
    /// dropped). The per-voice `model` + `instructions` carried on the seeded Voice are honored
    /// end-to-end: a book render synthesizes through the recorded instruct model + description; an
    /// audition plays the bundled WAV.
    ///
    /// NOTE: the bundled audition WAVs in `Resources/VoiceSamples/preset-*.wav` were rendered with the
    /// OLD model/prompt (the flash model with no instruction, or Kai's retired audiobook directive) and
    /// are now STALE. They need to be REGENERATED on-device with the instruct model + each voice's
    /// `description` below so an audition matches what a book render produces. That regeneration can't be
    /// done in this environment (no API key / no network) — it must happen on a real device with a key.
    static let presetSeeds: [(id: String, voice: String, gender: String, tone: String, description: String, instructed: Bool)] = [
        ("preset.jennifer", "Jennifer", "Female", "Cinematic American English — polished, clear",
            "Polished female American narrator with a warm, cinematic voice.", true),
        ("preset.ryan",     "Ryan",     "Male",   "Expressive & dramatic — great for fiction",
            "Dramatic male movie-trailer narrator with a deep, cinematic voice.", true),
        ("preset.neil",     "Neil",     "Male",   "Clear, news-anchor voice",
            "Authoritative male documentary narrator with a deep, steady voice.", true),
        ("preset.ethan",    "Ethan",    "Male",   "Warm & energetic",
            "Warm male storyteller with a smooth, friendly voice.", true),
        ("preset.maia",     "Maia",     "Female", "Intelligent & gentle",
            "Intelligent female British narrator with a clear, elegant voice.", true),
        ("preset.serena",   "Serena",   "Female", "Gentle & soft",
            "Gentle female narrator with a soft, warm voice.", true),
        ("preset.cherry",   "Cherry",   "Female", "Friendly & bright",
            "Bright, friendly female narrator with a clear, expressive voice.", true),
        ("preset.kai",      "Kai",      "Male",   "Calm, soothing audiobook narration",
            "Calm male narrator with a deep, soft, soothing voice.", true),
    ]

    /// Build a `Voice` from one preset seed. Every preset is now `instructed`, so each is pinned to the
    /// instruct model (`DashScopeClient.instructTTSModel`) and carries its per-voice `description` as
    /// `instructions` (a short voice DESCRIPTION, not a pacing directive). `buildSynthBody` sends that
    /// description with the optimizer off, so the model hears the exact words. Presets audition from
    /// their bundled WAV; the model/instruction drive a later book render. `name == providerVoiceId` so
    /// the API voice id and the display name agree. (The `instructed` flag is retained on the tuple so a
    /// future preset could opt back out to the plain flash model with no description.)
    private static func makePresetVoice(_ seed: (id: String, voice: String, gender: String, tone: String, description: String, instructed: Bool)) -> Voice {
        Voice(id: seed.id, name: seed.voice, kind: .preset, providerVoiceId: seed.voice,
              model: seed.instructed ? DashScopeClient.instructTTSModel : DashScopeClient.defaultTTSModel,
              instructions: seed.instructed ? seed.description : nil,
              gender: seed.gender, tone: seed.tone)
    }

    /// Where sample WAVs live. Caches is the only persistently-writable location on tvOS
    /// (Application Support / Documents are read-only on device), matching CoverStore/ImportedBooks.
    /// `nonisolated` so the nonisolated `Voice.sampleURL` (and any background reader) can resolve a
    /// path without hopping to the main actor — it touches only the filesystem, not actor state.
    nonisolated static var samplesDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Readalong/Voices", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Backing store override hook (so tests can use a scratch suite, like CoverStore.defaults).
    static var defaults: UserDefaults = .standard

    private(set) var voices: [Voice] = []

    init() {
        voices = Self.load()
        seedPresetsIfNeeded()
    }

    /// Test seam: force the persisted presets-version marker, so a test can simulate a user upgrading
    /// FROM an older preset set (write old voices + an old marker, then construct a `VoiceStore` and
    /// assert the migration replaced them). No effect in production.
    static func _setPresetsVersionForTesting(_ version: Int) {
        defaults.set(version, forKey: presetsVersionKey)
    }

    // MARK: - Persistence

    private static func load() -> [Voice] {
        guard let data = defaults.data(forKey: storeKey),
              let decoded = try? JSONDecoder().decode([Voice].self, from: data) else { return [] }
        return decoded
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(voices) {
            Self.defaults.set(data, forKey: Self.storeKey)
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// Seed / migrate the built-in presets, preserving the user's own designed & cloned voices.
    ///
    /// Two cases, both keyed off `presetsVersionKey`:
    ///   * **Stale (or absent) marker** — a fresh install, or a user upgrading from an older preset set
    ///     (e.g. the v1 set, or the v0 invented-label presets). We REPLACE every `.preset` voice with
    ///     the current `presetSeeds` in one shot (drop old presets, keep designed/cloned, append the new
    ///     eight) and write the current marker. This swaps in the audiobook-narration set and removes
    ///     retired ids (Aiden, Katerina) without ever touching the user's saved voices. Because we
    ///     replace wholesale by `.preset` kind (not by id), there's no duplication.
    ///   * **Current marker** — only restore any preset that's gone missing (the user deleted it; we
    ///     re-add it by its stable id), so the built-ins are always present without clobbering anything.
    ///
    /// After a migration, a persisted default narrator (`ApiKeyStore.defaultVoiceId`) might point at a
    /// preset we just removed (e.g. Aiden/Katerina) — `reconcileDefaultNarrator` falls it back to a
    /// present preset (Jennifer) so nothing references a missing voice.
    private func seedPresetsIfNeeded() {
        let storedVersion = Self.defaults.integer(forKey: Self.presetsVersionKey)  // 0 if never set
        var changed = false

        if storedVersion < Self.currentPresetsVersion {
            // Migrate: keep the user's designed/cloned voices, swap the whole preset set for the new one.
            let userVoices = voices.filter { $0.kind != .preset }
            voices = userVoices + Self.presetSeeds.map(Self.makePresetVoice)
            Self.defaults.set(Self.currentPresetsVersion, forKey: Self.presetsVersionKey)
            reconcileDefaultNarrator()
            changed = true
        } else {
            // Up to date: just restore any preset the user deleted (matched by stable id → no dupes).
            for seed in Self.presetSeeds where !voices.contains(where: { $0.id == seed.id }) {
                voices.append(Self.makePresetVoice(seed))
                changed = true
            }
        }

        if changed { persist() }
    }

    /// If the persisted default-narrator provider id points at a voice that no longer exists (e.g. a
    /// preset retired by a migration, like Chelsie/Vincent), fall back gracefully: prefer the first
    /// current preset (Jennifer), or clear the key if somehow no presets exist. Leaves a valid default
    /// (including one that points at a user's designed/cloned voice) untouched. Writes the same
    /// UserDefaults key `ApiKeyStore` reads, so the change is picked up with no extra wiring.
    private func reconcileDefaultNarrator() {
        guard let current = Self.defaults.string(forKey: Self.defaultNarratorKey) else { return }
        let exists = voices.contains { $0.providerVoiceId == current }
        guard !exists else { return }   // still valid (a preset or the user's own voice) — leave it
        if let fallback = voices.first(where: { $0.kind == .preset })?.providerVoiceId {
            Self.defaults.set(fallback, forKey: Self.defaultNarratorKey)
        } else {
            Self.defaults.removeObject(forKey: Self.defaultNarratorKey)
        }
    }

    // MARK: - CRUD

    func add(_ voice: Voice) {
        voices.append(voice)
        persist()
    }

    /// Replace an existing voice (matched by id). No-op if the id isn't present.
    func update(_ voice: Voice) {
        guard let idx = voices.firstIndex(where: { $0.id == voice.id }) else { return }
        voices[idx] = voice
        persist()
    }

    func rename(id: String, to name: String) {
        guard let idx = voices.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        voices[idx].name = trimmed
        persist()
    }

    /// Delete a voice locally and remove its sample file. Does NOT delete a cloned voice
    /// server-side (mirrors cloud_voices.remove_voice — DashScope owns the authoritative list;
    /// this is a convenience cache). Presets can be removed too; they re-seed on next launch.
    func delete(id: String) {
        guard let idx = voices.firstIndex(where: { $0.id == id }) else { return }
        if let file = voices[idx].sampleFile {
            try? FileManager.default.removeItem(at: Self.samplesDir.appendingPathComponent(file))
        }
        voices.remove(at: idx)
        persist()
    }

    /// Save (or replace) the sample WAV for a voice. Writes the bytes to `samplesDir` under a
    /// stable per-voice name and records the basename on the voice. Returns the saved URL.
    @discardableResult
    func saveSample(_ wav: Data, for voiceId: String) -> URL? {
        guard let idx = voices.firstIndex(where: { $0.id == voiceId }) else { return nil }
        let name = "sample-\(voiceId).wav"
        let url = Self.samplesDir.appendingPathComponent(name)
        do {
            try wav.write(to: url, options: .atomic)
        } catch {
            return nil   // out of space etc. — caller surfaces a friendly message
        }
        voices[idx].sampleFile = name
        persist()
        return url
    }

    func voice(id: String) -> Voice? { voices.first { $0.id == id } }
}
