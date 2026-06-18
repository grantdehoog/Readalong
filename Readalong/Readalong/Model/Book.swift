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
        let s1 = SyncLoader.bundled("eoe_sentence")
        let s2 = SyncLoader.bundled("eoe_paragraph")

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

        return [eoe]
    }()
}
