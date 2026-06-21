import Foundation
import AVFoundation

/// WAV parsing, real-duration measurement, and concatenation for book generation.
///
/// The brief is explicit on two points:
///   * **Don't trust the WAV header for duration.** DashScope's WAV headers can carry wrong
///     `data`-chunk / RIFF sizes. We measure duration from the *actual decoded PCM*, not a header
///     field: `realDurationSeconds` finds the `data` chunk, uses its true byte span (clamped to the
///     bytes actually present), and divides sample frames by the real sample rate.
///   * **Concatenate the chunk WAVs into one chapter audio** (all clips are 24 kHz / 16-bit / mono).
///     `concatenate` parses each input's PCM, validates the format matches, and writes one canonical
///     WAV with a single correct header — so the chapter file's own header is right even if the
///     inputs' weren't.
///
/// This is a pure-Foundation RIFF parser (no AVFoundation needed for the math), which makes it
/// unit-testable without real audio files. `realDurationSecondsViaAVFoundation` is provided as the
/// on-device cross-check the brief mentions (`AVAudioFile.length / sampleRate`); the byte-accurate
/// parser is the primary path because it's deterministic and testable here.
enum WAVTool {

    /// Canonical clip format for DashScope qwen3-tts output (matches the Python pipeline + the
    /// inline-PCM fallback in `DashScopeClient`). The concatenated chapter is written in this format.
    static let sampleRate: UInt32 = 24_000
    static let bitsPerSample: UInt16 = 16
    static let channels: UInt16 = 1

    enum WAVError: LocalizedError {
        case notRIFF
        case noDataChunk
        case formatMismatch(String)
        case empty
        var errorDescription: String? {
            switch self {
            case .notRIFF:            return "That audio isn't a WAV file."
            case .noDataChunk:        return "The WAV file has no audio data."
            case .formatMismatch(let m): return "WAV format mismatch: \(m)"
            case .empty:              return "No audio to combine."
            }
        }
    }

    /// The PCM `data` chunk of a WAV plus the format we parsed from `fmt `.
    struct PCM {
        var sampleRate: UInt32
        var channels: UInt16
        var bitsPerSample: UInt16
        var data: Data          // raw little-endian PCM samples (the `data` chunk payload)

        /// Bytes per sample frame (all channels).
        var blockAlign: Int { Int(channels) * Int(bitsPerSample) / 8 }
        /// Number of complete sample frames actually present in `data`.
        var frameCount: Int { blockAlign > 0 ? data.count / blockAlign : 0 }
        /// **Real** duration from decoded frames — never from a header duration field.
        var durationSeconds: Double { sampleRate > 0 ? Double(frameCount) / Double(sampleRate) : 0 }
    }

    // MARK: - Parsing

    /// Parse a WAV's `fmt ` + `data` chunks. Robust to a wrong `data` size field: we walk the chunk
    /// list, and for the `data` chunk we take `min(declaredSize, bytesRemaining)` so a bogus header
    /// length can't make us read past the buffer (DashScope headers can lie about this).
    static func parse(_ wav: Data) throws -> PCM {
        let bytes = [UInt8](wav)
        guard bytes.count >= 12,
              bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,  // "RIFF"
              bytes[8] == 0x57, bytes[9] == 0x41, bytes[10] == 0x56, bytes[11] == 0x45 // "WAVE"
        else { throw WAVError.notRIFF }

        var i = 12
        var fmt: (sr: UInt32, ch: UInt16, bps: UInt16)?
        var pcmData: Data?

        while i + 8 <= bytes.count {
            let id = String(bytes: bytes[i..<i+4], encoding: .ascii) ?? ""
            let declared = readLE32(bytes, i + 4)
            let bodyStart = i + 8
            let remaining = bytes.count - bodyStart
            // Clamp to bytes actually present — the load-bearing guard against bad header sizes.
            let size = min(Int(declared), max(0, remaining))

            if id == "fmt " && size >= 16 {
                let ch = readLE16(bytes, bodyStart + 2)
                let sr = readLE32(bytes, bodyStart + 4)
                let bps = readLE16(bytes, bodyStart + 14)
                fmt = (sr, ch, bps)
            } else if id == "data" {
                pcmData = Data(bytes[bodyStart..<bodyStart + size])
                // `data` is conventionally last; stop here using the clamped span.
                break
            }
            // Chunks are word-aligned: an odd size carries a pad byte.
            var advance = 8 + Int(declared)
            if Int(declared) % 2 == 1 { advance += 1 }
            // Never let a corrupt/zero size stall or rewind the walk.
            if advance < 8 { advance = 8 + size + (size % 2) }
            i += advance
        }

        guard let f = fmt else { throw WAVError.formatMismatch("missing fmt chunk") }
        guard let d = pcmData else { throw WAVError.noDataChunk }
        return PCM(sampleRate: f.sr, channels: f.ch, bitsPerSample: f.bps, data: d)
    }

    /// **Real** duration (seconds) of a WAV measured from its decoded PCM frames, ignoring any
    /// header duration field. Returns 0 for unparseable/empty audio rather than throwing, so a
    /// degenerate chunk can't abort timing assembly (the generator decides how to handle a 0).
    static func realDurationSeconds(_ wav: Data) -> Double {
        (try? parse(wav))?.durationSeconds ?? 0
    }

    /// On-device cross-check using AVFoundation (`AVAudioFile.length / sampleRate`), as the brief
    /// suggests. Writes the bytes to a temp file because `AVAudioFile` needs a URL. Not used in the
    /// primary path (the byte-accurate parser is deterministic + testable); kept so the duration
    /// can be verified against the decoder on real hardware. VERIFY ON DEVICE.
    static func realDurationSecondsViaAVFoundation(_ wav: Data) -> Double? {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("dur-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (try? wav.write(to: tmp)) != nil else { return nil }
        guard let file = try? AVAudioFile(forReading: tmp) else { return nil }
        let sr = file.fileFormat.sampleRate
        guard sr > 0 else { return nil }
        return Double(file.length) / sr
    }

    // MARK: - Concatenation

    /// One concatenated chapter: the WAV bytes + the per-input real durations (in order), so the
    /// caller can build cumulative segment times without re-measuring.
    struct Concatenation {
        var wav: Data
        var durations: [Double]          // real duration of each input, in input order
        var totalDuration: Double { durations.reduce(0, +) }
    }

    /// Concatenate `wavs` (each a full WAV) into a single canonical WAV, returning the combined
    /// bytes and each input's **real** measured duration. All inputs must share one PCM format
    /// (sample rate / channels / bit depth) — DashScope clips are uniformly 24 kHz/16-bit/mono, so
    /// this holds; a mismatch throws rather than producing skewed audio. The output header is
    /// written fresh and correct from the concatenated PCM length.
    static func concatenate(_ wavs: [Data]) throws -> Concatenation {
        guard !wavs.isEmpty else { throw WAVError.empty }
        var format: (sr: UInt32, ch: UInt16, bps: UInt16)?
        var pcm = Data()
        var durations: [Double] = []

        for w in wavs {
            let p = try parse(w)
            if let f = format {
                guard f.sr == p.sampleRate, f.ch == p.channels, f.bps == p.bitsPerSample else {
                    throw WAVError.formatMismatch(
                        "expected \(f.sr)Hz/\(f.ch)ch/\(f.bps)bit, got \(p.sampleRate)Hz/\(p.channels)ch/\(p.bitsPerSample)bit")
                }
            } else {
                format = (p.sampleRate, p.channels, p.bitsPerSample)
            }
            // Append only COMPLETE sample frames. A segment whose `data` payload isn't a whole
            // multiple of `blockAlign` (an odd/partial trailing byte — a truncated download, or a
            // header that over-declared by a byte) would otherwise byte-SHIFT every following
            // segment's samples, turning the rest of the chapter into noise. Drop the stray bytes so
            // each segment starts frame-aligned and the concatenated frame count equals the sum of the
            // per-segment `frameCount`s the `durations` are derived from.
            let frameBytes = p.frameCount * p.blockAlign
            pcm.append(p.data.prefix(frameBytes))
            durations.append(p.durationSeconds)
        }

        let f = format!
        let out = wrapPCM(pcm, sampleRate: f.sr, bitsPerSample: f.bps, channels: f.ch)
        return Concatenation(wav: out, durations: durations)
    }

    /// Wrap raw little-endian PCM in a minimal canonical WAV container with a correct header
    /// computed from the payload length. (Mirrors `DashScopeClient.wrapPCMAsWAV`, kept here so the
    /// concatenator is self-contained and testable.)
    static func wrapPCM(_ pcm: Data, sampleRate: UInt32 = sampleRate,
                        bitsPerSample: UInt16 = bitsPerSample, channels: UInt16 = channels) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm.count)
        let riffSize = 36 + dataSize

        var header = Data()
        func ascii(_ s: String) { header.append(contentsOf: Array(s.utf8)) }
        func le32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }

        ascii("RIFF"); le32(riffSize); ascii("WAVE")
        ascii("fmt "); le32(16); le16(1)        // PCM
        le16(channels); le32(sampleRate); le32(byteRate)
        le16(blockAlign); le16(bitsPerSample)
        ascii("data"); le32(dataSize)

        var out = header
        out.append(pcm)
        return out
    }

    // MARK: - little-endian readers

    private static func readLE16(_ b: [UInt8], _ i: Int) -> UInt16 {
        guard i + 1 < b.count else { return 0 }
        return UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }
    private static func readLE32(_ b: [UInt8], _ i: Int) -> UInt32 {
        guard i + 3 < b.count else { return 0 }
        return UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }
}
