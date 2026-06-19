import SwiftUI

// MARK: - Sync segment

struct SyncSegment: Identifiable, Hashable {
    let index: Int
    let start: Double
    let end: Double
    let text: String
    var id: Int { index }
    var duration: Double { max(0.0001, end - start) }
}

// MARK: - Chapter

struct Chapter: Identifiable, Hashable {
    let id: String
    let title: String
    let audioResource: String?     // bundled .wav name (no extension)
    let audioURL: URL?             // imported audio file
    let segments: [SyncSegment]
    let duration: Double
    /// Offset (seconds) of this chapter inside a *shared* combined audio file.
    /// 0 when the chapter has its own audio file (bundled books, v1 packages).
    var audioStart: Double = 0
}

// MARK: - Book

struct Book: Identifiable, Hashable {
    let id: String
    let title: String
    let author: String
    let model: String
    let voice: String
    let coverAsset: String?        // bundled asset name
    let coverURL: URL?             // imported cover file
    let accentHex: UInt32
    let accent2Hex: UInt32
    let chapters: [Chapter]

    var accent: Color { Color(hex: accentHex) }
    var accent2: Color { Color(hex: accent2Hex) }
    var totalDuration: Double { chapters.reduce(0) { $0 + $1.duration } }
    var hasChapters: Bool { chapters.count > 1 }
    var isImported: Bool { id.hasPrefix("import-") }

    static func == (l: Book, r: Book) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

// MARK: - Sync JSON loading

private struct SyncFile: Decodable {
    let duration: Double?
    let segments: [Seg]
    struct Seg: Decodable {
        let start: Double
        let end: Double
        let display_text: String?
        let text: String?
    }
}

enum SyncLoader {
    static func bundled(_ resource: String) -> (segments: [SyncSegment], duration: Double) {
        guard let url = Bundle.main.url(forResource: resource, withExtension: "json") else { return ([], 0) }
        return fromURL(url)
    }

    static func fromURL(_ url: URL) -> (segments: [SyncSegment], duration: Double) {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(SyncFile.self, from: data)
        else { return ([], 0) }
        let segs = file.segments.enumerated().map { i, s in
            SyncSegment(index: i, start: s.start, end: s.end,
                        text: clean(s.display_text ?? s.text ?? ""))
        }
        return (segs, file.duration ?? segs.last?.end ?? 0)
    }

    static func clean(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\n", with: " ")
        s = s.replacingOccurrences(of: #" +"#, with: " ", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespaces)
        s = s.replacingOccurrences(of: #"^(Chapter \d+) \d+ "#, with: "$1 · ", options: .regularExpression)
        return s
    }
}

// MARK: - Bundled catalog

enum Catalog {
    static let models = [
        "Qwen3-TTS 1.7B VoiceDesign", "Qwen3-TTS 0.6B Base", "Higgs Audio v3 TTS 4B",
        "Kokoro 82M", "Qwen3.5 4B MLX", "Qwen3.6 27B MLX 8-bit",
    ]

    static let bundled: [Book] = {
        // The two bundled demo clips. Every bundled book reuses these so the whole catalog is
        // playable offline with no extra audio assets — they exist mainly so the library's
        // sort/reorder can actually be exercised with more than one title.
        let s1 = SyncLoader.bundled("eoe_sentence")
        let s2 = SyncLoader.bundled("eoe_paragraph")

        /// Build a playable sample book that shares the demo audio. Each gets a distinct id/title/
        /// author and accent pair so its generated cover and alphabetical position are obviously
        /// different; the chapter titles stay generic ("Sample · …") to signal it's demo content.
        func sample(_ id: String, _ title: String, _ author: String,
                    model: String, voice: String,
                    accent: UInt32, accent2: UInt32, coverAsset: String? = nil) -> Book {
            Book(
                id: id, title: title, author: author,
                model: model, voice: voice,
                coverAsset: coverAsset, coverURL: nil,
                accentHex: accent, accent2Hex: accent2,
                chapters: [
                    Chapter(id: "\(id)-c1", title: "Sample · Part One",
                            audioResource: "eoe_sentence", audioURL: nil,
                            segments: s1.segments, duration: s1.duration),
                    Chapter(id: "\(id)-c2", title: "Sample · Part Two",
                            audioResource: "eoe_paragraph", audioURL: nil,
                            segments: s2.segments, duration: s2.duration),
                ])
        }

        // East of Eden keeps its real bundled cover art; the rest fall back to generated gradient
        // covers, which is exactly why each carries a distinct accent pair (so they look unique).
        let eoe = Book(
            id: "eoe", title: "East of Eden", author: "John Steinbeck",
            model: "Qwen3-TTS 1.7B VoiceDesign", voice: "Warm mature literary narrator",
            coverAsset: "cover_california_spring", coverURL: nil,
            accentHex: 0x65D1FF, accent2Hex: 0xB6F09C,
            chapters: [
                Chapter(id: "eoe-c1", title: "Chapter 1 · The Valley",
                        audioResource: "eoe_sentence", audioURL: nil,
                        segments: s1.segments, duration: s1.duration),
                Chapter(id: "eoe-c2", title: "Chapter 1 · The River",
                        audioResource: "eoe_paragraph", audioURL: nil,
                        segments: s2.segments, duration: s2.duration),
            ])

        // Public-domain classics so A→Z vs Z→A reorders visibly. Distinct accents → distinct covers.
        let samples = [
            sample("sample-alice", "Alice's Adventures in Wonderland", "Lewis Carroll",
                   model: "Kokoro 82M", voice: "Bright playful storyteller",
                   accent: 0xFF8FB1, accent2: 0xFFD27A),
            sample("sample-frankenstein", "Frankenstein", "Mary Shelley",
                   model: "Higgs Audio v3 TTS 4B", voice: "Brooding gothic narrator",
                   accent: 0x7FE3B0, accent2: 0x3FA6FF),
            sample("sample-moby", "Moby-Dick", "Herman Melville",
                   model: "Qwen3-TTS 0.6B Base", voice: "Weathered seafaring baritone",
                   accent: 0x4FC3E8, accent2: 0x9C8CFF),
            sample("sample-pride", "Pride and Prejudice", "Jane Austen",
                   model: "Qwen3-TTS 1.7B VoiceDesign", voice: "Crisp witty Regency narrator",
                   accent: 0xC79BFF, accent2: 0xFF9FD0),
            sample("sample-odyssey", "The Odyssey", "Homer",
                   model: "Qwen3.5 4B MLX", voice: "Epic resonant bard",
                   accent: 0xFFC24B, accent2: 0xFF7A59),
            sample("sample-treasure", "Treasure Island", "Robert Louis Stevenson",
                   model: "Kokoro 82M", voice: "Adventurous spirited narrator",
                   accent: 0x6FE0C8, accent2: 0xFFE06A),
        ]

        return [eoe] + samples
    }()
}
