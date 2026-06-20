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
    // Human-readable descriptors for the built-in presets. Per product direction the preset row shows
    // ONLY the gender ("Female" / "Male"), so the seeds set `tone` to an empty string and the row's
    // subtitle renders the gender alone — `tone` is retained on the model (not removed) so a richer
    // descriptor can be reinstated later without a schema change. Both are optional + decoded with
    // `decodeIfPresent`, defaulting to nil, so voices persisted before these fields existed (and
    // designed/cloned voices, which carry no preset descriptor) still decode cleanly. `tone` doubles as
    // the optional style summary line for a *designed* voice (see `VoiceRow.subtitle`).
    var gender: String?            // "Female" / "Male" for presets; nil otherwise
    var tone: String?              // designed-voice style summary; empty/nil for presets (gender-only row)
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
    /// v4 = description set (RETIRED): every preset rendered on the instruct model with a voice-
    /// DESCRIPTION instruction. Wrong twice over — the instruct model REJECTS several voices (Aiden,
    /// Jennifer, Ryan all 400 with "Voice '…' is not supported"), so those presets silently broke book
    /// renders, and on the voices it does accept the instruct model still over-paces ("choppy"). Both
    /// verified against the live account.
    /// v5 = clean 4-voice set: four presets, all on plain flash (Jennifer, Aiden, Maia, Kai).
    /// v6 = US + UK set (the requested 2-American / 2-British split): Jennifer + Aiden stay American on
    /// flash; Florence + Oliver are BRITISH voices minted via voice design (`qwen-voice-design` →
    /// `qwen3-tts-vd-2026-01-26`) because the qwen3-tts catalog has no native British voice. Their voice
    /// ids are account-specific — see `britishMaleVoiceId` / `britishFemaleVoiceId`.
    private static let presetsVersionKey = "create.voices.presetsSeedVersion"
    private static let currentPresetsVersion = 6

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

    /// The two BRITISH narrator voices, minted via the voice-DESIGN model (`qwen-voice-design`) because
    /// the qwen3-tts catalog has NO native British voice. These ids were created against THIS account and
    /// are account-specific; they synthesize on `DashScopeClient.voiceDesignTTSModel`. A bundled audition
    /// sample ships for each as `preset-<lowercased id>.wav`. If a book render ever fails for one with an
    /// unknown-voice error, re-mint the voice (the same `qwen-voice-design` create call) and update the id.
    static let britishMaleVoiceId = "qwen-tts-vd-britm-voice-20260620034207092-9d0c"
    static let britishFemaleVoiceId = "qwen-tts-vd-britf-voice-20260620034219149-12ea"

    /// The four curated built-in presets — two female, two male, split American / British (the requested
    /// US+UK set). A bundled audition sample ships for each (`preset-<lowercased providerVoiceId>.wav`).
    /// Stable seed ids so re-seeding never duplicates them. Order here is the display order.
    ///
    /// `voice` is the API voice id; `model` is the synthesis model the voice is valid on:
    ///   * Jennifer / Aiden — real qwen3-tts catalog voices (American), on the plain **flash** model with
    ///     no style instruction. Flash is natural (the instruct model over-paces = "choppy") and supports
    ///     them (the instruct model 400s "not supported" for Aiden/Jennifer — that was the v4 bug).
    ///   * Florence / Oliver — BRITISH voices designed via `qwen-voice-design`, so `voice` is an opaque
    ///     account-specific design id and `model` is the voice-design model. Their display `name` differs
    ///     from `voice` (the id is not human-readable).
    /// All verified against the live account: each voice synthesizes fresh text on its recorded model.
    ///
    /// `tone` is intentionally EMPTY ("") for every preset: per product direction the preset rows show
    /// only the gender ("Female" / "Male"), not a tone/accent description. The field is kept in the tuple
    /// (rather than removed) so the descriptor can be reinstated later without reshaping the seed, and so
    /// `makePresetVoice` keeps passing it straight through to `Voice.tone`. `VoiceRow.subtitle` renders a
    /// preset as just its `gender`, so an empty `tone` here is the source of that behavior — do not put
    /// accent/tone text back here unless you also intend it to appear in the row.
    static let presetSeeds: [(id: String, name: String, voice: String, gender: String, tone: String, model: String)] = [
        ("preset.jennifer", "Jennifer", "Jennifer",              "Female", "",  DashScopeClient.defaultTTSModel),
        ("preset.florence", "Florence", britishFemaleVoiceId,    "Female", "",  DashScopeClient.voiceDesignTTSModel),
        ("preset.aiden",    "Aiden",    "Aiden",                 "Male",   "",  DashScopeClient.defaultTTSModel),
        ("preset.oliver",   "Oliver",   britishMaleVoiceId,      "Male",   "",  DashScopeClient.voiceDesignTTSModel),
    ]

    /// Build a `Voice` from one preset seed. The seed carries an explicit `model` (flash for the American
    /// voices, the voice-design model for the British ones) and a display `name` that may differ from the
    /// API `voice` id (the British design ids aren't human-readable). No style instruction — presets read
    /// in their natural voice. An audition plays the bundled WAV; the `model` drives a later book render.
    private static func makePresetVoice(_ seed: (id: String, name: String, voice: String, gender: String, tone: String, model: String)) -> Voice {
        Voice(id: seed.id, name: seed.name, kind: .preset, providerVoiceId: seed.voice,
              model: seed.model, gender: seed.gender, tone: seed.tone)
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
