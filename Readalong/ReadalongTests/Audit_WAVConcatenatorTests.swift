import XCTest
@testable import Readalong

/// Audit tests (Agent 2) hardening `WAVTool` — the RIFF/WAVE parser + concatenator that assembles a
/// chapter's audio from per-chunk DashScope WAVs. These lock in the byte-math fixes:
///   * **frame-alignment on concat** — a segment whose `data` payload isn't a whole number of sample
///     frames (a truncated download, or a header that over-declares by a byte) must NOT byte-shift the
///     following segments' samples (which would turn the chapter into noise);
///   * **duration is measured from real PCM frames**, never a (possibly lying) header size field;
///   * header round-trips with correct `data`/RIFF sizes;
///   * defensive parsing of odd chunk sizes / padding / unknown chunks.
///
/// All pure + deterministic (no audio files, no network).
final class Audit_WAVConcatenatorTests: XCTestCase {

    // MARK: - WAV builders

    /// A canonical 24kHz/16-bit/mono WAV with `frames` silent frames. `declaredDataSize` overrides the
    /// `data` chunk's size field (to forge a lying header); `extraDataBytes` appends stray bytes to the
    /// `data` payload (to forge a non-frame-aligned / truncated segment).
    private func makeWAV(frames: Int,
                         sampleRate: UInt32 = 24_000,
                         channels: UInt16 = 1,
                         bits: UInt16 = 16,
                         declaredDataSize: UInt32? = nil,
                         extraDataBytes: Int = 0) -> Data {
        let blockAlign = Int(channels) * Int(bits) / 8
        var pcm = Data(count: frames * blockAlign)
        if extraDataBytes > 0 { pcm.append(Data(repeating: 0x7F, count: extraDataBytes)) }
        let declared = declaredDataSize ?? UInt32(pcm.count)
        let byteRate = sampleRate * UInt32(channels) * UInt32(bits / 8)
        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: Array(s.utf8)) }
        func le32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        ascii("RIFF"); le32(36 + declared); ascii("WAVE")
        ascii("fmt "); le32(16); le16(1); le16(channels); le32(sampleRate); le32(byteRate)
        le16(UInt16(blockAlign)); le16(bits)
        ascii("data"); le32(declared)
        d.append(pcm)
        return d
    }

    // MARK: - The frame-alignment fix (the load-bearing concat bug)

    /// A segment with a stray partial-frame byte must not byte-shift the NEXT segment. We make segment
    /// A out of a known non-zero sample plus one extra stray byte, and segment B out of a different
    /// known sample; after concat, segment B's first frame must still decode to B's sample value
    /// (i.e. it's still frame-aligned), not a byte-shifted mash of A's stray byte + B.
    func testConcatTrimsPartialFrameSoNextSegmentStaysAligned() throws {
        // Segment A: one real frame (0x1122) + one stray byte (0x33) → 3 bytes of `data`.
        var aPCM = Data([0x22, 0x11])            // little-endian sample 0x1122
        aPCM.append(0x33)                         // stray partial-frame byte
        let a = wrapRaw(aPCM)
        // Segment B: two real frames (0xAABB, 0xCCDD).
        let bPCM = Data([0xBB, 0xAA, 0xDD, 0xCC])
        let b = wrapRaw(bPCM)

        let out = try WAVTool.concatenate([a, b])
        let reparsed = try WAVTool.parse(out.wav)
        // 1 frame (A, stray byte dropped) + 2 frames (B) = 3 frames, 6 bytes — NOT 7.
        XCTAssertEqual(reparsed.frameCount, 3)
        XCTAssertEqual(reparsed.data.count, 6, "the stray partial-frame byte must be dropped")
        // B's first frame begins exactly at byte 2 and reads 0xBB,0xAA — unshifted.
        let bytes = [UInt8](reparsed.data)
        XCTAssertEqual(Array(bytes[2..<4]), [0xBB, 0xAA], "next segment must remain frame-aligned")
    }

    /// Per-segment durations come from each segment's whole-frame count, and the concatenated file's
    /// own frame count must equal the SUM of those — even when a segment carried a stray byte. (Before
    /// the fix the stray byte inflated the concatenated frame count past the summed durations.)
    func testConcatFrameCountEqualsSumOfSegmentDurations() throws {
        let a = makeWAV(frames: 12_000, extraDataBytes: 1)   // 0.5s + 1 stray byte
        let b = makeWAV(frames: 6_000)                        // 0.25s
        let out = try WAVTool.concatenate([a, b])
        XCTAssertEqual(out.durations, [0.5, 0.25])
        let reparsed = try WAVTool.parse(out.wav)
        XCTAssertEqual(reparsed.frameCount, 18_000)           // 12000 + 6000, stray byte dropped
        XCTAssertEqual(reparsed.durationSeconds, out.totalDuration, accuracy: 1e-9)
    }

    // MARK: - Duration from real frames, not the header field

    func testDurationIgnoresLyingHeaderSize() {
        // Header claims a huge data size; real payload is exactly 1.0s of frames.
        let wav = makeWAV(frames: 24_000, declaredDataSize: 9_999_999)
        XCTAssertEqual(WAVTool.realDurationSeconds(wav), 1.0, accuracy: 1e-9)
        let pcm = try? WAVTool.parse(wav)
        XCTAssertEqual(pcm?.frameCount, 24_000, "clamped to bytes actually present")
    }

    func testDurationClampsWhenHeaderOverDeclaresButBytesAreShort() {
        // Header says 24000 frames but only 12000 frames of bytes are actually present.
        let wav = makeWAV(frames: 12_000, declaredDataSize: UInt32(24_000 * 2))
        XCTAssertEqual(WAVTool.realDurationSeconds(wav), 0.5, accuracy: 1e-9)
    }

    func testParsePCMComputedProperties() throws {
        let p = try WAVTool.parse(makeWAV(frames: 1000))
        XCTAssertEqual(p.blockAlign, 2)
        XCTAssertEqual(p.frameCount, 1000)
        XCTAssertEqual(p.sampleRate, 24_000)
        XCTAssertEqual(p.channels, 1)
        XCTAssertEqual(p.bitsPerSample, 16)
    }

    // MARK: - Header round-trip / wrapPCM

    func testWrapPCMWritesCorrectDataAndRiffSizes() throws {
        let pcm = Data(count: 2000)                    // 1000 frames @ 16-bit mono
        let wav = WAVTool.wrapPCM(pcm)
        let bytes = [UInt8](wav)
        // 44-byte canonical header, then the payload.
        XCTAssertEqual(wav.count, 44 + 2000)
        // RIFF size at offset 4 = 36 + dataSize; data size at offset 40 = pcm.count (little-endian).
        XCTAssertEqual(le32(bytes, 4), UInt32(36 + 2000))
        XCTAssertEqual(le32(bytes, 40), 2000)
        // Re-parsing yields the same payload length back.
        let reparsed = try WAVTool.parse(wav)
        XCTAssertEqual(reparsed.data.count, 2000)
        XCTAssertEqual(reparsed.frameCount, 1000)
    }

    func testConcatenatePreservesFormatInOutputHeader() throws {
        let out = try WAVTool.concatenate([makeWAV(frames: 100), makeWAV(frames: 200)])
        let bytes = [UInt8](out.wav)
        // fmt fields: channels @ 22, sampleRate @ 24, bitsPerSample @ 34.
        XCTAssertEqual(le16(bytes, 22), 1)            // mono
        XCTAssertEqual(le32(bytes, 24), 24_000)       // 24kHz
        XCTAssertEqual(le16(bytes, 34), 16)           // 16-bit
    }

    // MARK: - Format-mismatch + error paths

    func testConcatRejectsSampleRateMismatch() {
        XCTAssertThrowsError(try WAVTool.concatenate([makeWAV(frames: 100, sampleRate: 24_000),
                                                      makeWAV(frames: 100, sampleRate: 16_000)]))
    }

    func testConcatRejectsChannelMismatch() {
        XCTAssertThrowsError(try WAVTool.concatenate([makeWAV(frames: 100, channels: 1),
                                                      makeWAV(frames: 100, channels: 2)]))
    }

    func testConcatEmptyThrows() {
        XCTAssertThrowsError(try WAVTool.concatenate([]))
    }

    func testParseNonRIFFThrows() {
        XCTAssertThrowsError(try WAVTool.parse(Data("definitely not a wav".utf8)))
    }

    func testRealDurationOfGarbageIsZeroNotCrash() {
        XCTAssertEqual(WAVTool.realDurationSeconds(Data([0x00, 0x01, 0x02])), 0)
        XCTAssertEqual(WAVTool.realDurationSeconds(Data()), 0)
    }

    // MARK: - Robust chunk-walking (padding + an unknown chunk before `data`)

    /// A WAV with a LIST/INFO chunk (correctly sized, with a word-pad byte for an odd length) before
    /// `data` must still be parsed: the walk skips the unknown chunk and finds the real audio.
    func testParseSkipsUnknownChunkBeforeData() throws {
        let pcm = Data(count: 4000)                    // 2000 frames
        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: Array(s.utf8)) }
        func le32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        let listBody = Data("INFOIART\u{0}\u{0}\u{0}\u{3}abc".utf8)   // odd length → needs a pad byte
        let riffSize = 4 /*WAVE*/ + (8 + 16) /*fmt*/ + (8 + listBody.count + (listBody.count % 2)) + (8 + pcm.count)
        ascii("RIFF"); le32(UInt32(riffSize)); ascii("WAVE")
        ascii("fmt "); le32(16); le16(1); le16(1); le32(24_000); le32(48_000); le16(2); le16(16)
        ascii("LIST"); le32(UInt32(listBody.count)); d.append(listBody)
        if listBody.count % 2 == 1 { d.append(0x00) }   // word-align pad byte
        ascii("data"); le32(UInt32(pcm.count)); d.append(pcm)

        let parsed = try WAVTool.parse(d)
        XCTAssertEqual(parsed.frameCount, 2000, "unknown chunk + its pad byte must be skipped cleanly")
        XCTAssertEqual(parsed.sampleRate, 24_000)
    }

    // MARK: - helpers

    /// Wrap raw PCM bytes verbatim (no frame rounding) into a WAV so a test can forge a non-aligned
    /// `data` payload. Distinct from `WAVTool.wrapPCM` only in intent (here the caller controls bytes).
    private func wrapRaw(_ pcm: Data) -> Data {
        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: Array(s.utf8)) }
        func le32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        ascii("RIFF"); le32(UInt32(36 + pcm.count)); ascii("WAVE")
        ascii("fmt "); le32(16); le16(1); le16(1); le32(24_000); le32(48_000); le16(2); le16(16)
        ascii("data"); le32(UInt32(pcm.count)); d.append(pcm)
        return d
    }

    private func le16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | (UInt16(b[i + 1]) << 8) }
    private func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }
}
