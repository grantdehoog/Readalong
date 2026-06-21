import XCTest
import SwiftUI
import UIKit
@testable import Readalong

/// Pass-2 deep bug-hunt regression tests for the PURE helpers reachable from the Reader / Library /
/// shared-component view layer. SwiftUI bodies can't be unit-tested, but the value-producing helpers
/// they lean on (time formatting for every chapter/bookmark row, the brand/cover hex→Color
/// initializer, the screenshot launch-arg parser, and the reading-font resolver) are pure and are
/// exercised here.
///
/// Locked regression: `formatTime` used to do `Int(seconds)` directly, which TRAPS when a corrupt
/// sync/manifest `duration`/`end` flows in as a Double outside Int's range (an imported package's
/// chapter duration is taken from JSON with no upper-bound clamp, then shown via `formatTime` in the
/// chapter list / bookmark sheet). It now clamps before the conversion.
final class Audit2_ReaderLibraryTests: XCTestCase {

    // MARK: - formatTime

    func testFormatTimeUnderAnHourIsMinutesSeconds() {
        XCTAssertEqual(formatTime(0), "0:00")
        XCTAssertEqual(formatTime(5), "0:05")
        XCTAssertEqual(formatTime(65), "1:05")
        XCTAssertEqual(formatTime(599), "9:59")
    }

    func testFormatTimeAtAndOverAnHourAddsHoursField() {
        XCTAssertEqual(formatTime(3600), "1:00:00")
        XCTAssertEqual(formatTime(3661), "1:01:01")
        XCTAssertEqual(formatTime(7325), "2:02:05")
    }

    func testFormatTimeFloorsFractionalSeconds() {
        // Truncation (not rounding): 1.9s reads as 1s, matching a monotonic clock display.
        XCTAssertEqual(formatTime(1.9), "0:01")
        XCTAssertEqual(formatTime(59.999), "0:59")
    }

    func testFormatTimeNegativeClampsToZero() {
        XCTAssertEqual(formatTime(-1), "0:00")
        XCTAssertEqual(formatTime(-12345), "0:00")
    }

    func testFormatTimeNonFiniteIsTreatedAsZero() {
        XCTAssertEqual(formatTime(.nan), "0:00")
        XCTAssertEqual(formatTime(.infinity), "0:00")
        XCTAssertEqual(formatTime(-.infinity), "0:00")
    }

    /// The crash regression: an absurd but FINITE duration (corrupt package) must not trap the
    /// `Int(_:)` conversion. Any non-empty time string is acceptable — the point is "no crash".
    func testFormatTimeHugeFiniteValueDoesNotCrash() {
        let huge = formatTime(1e30)                       // far beyond Int range → used to trap
        XCTAssertFalse(huge.isEmpty)
        let greatest = formatTime(Double.greatestFiniteMagnitude)
        XCTAssertFalse(greatest.isEmpty)
        // The cap keeps the field shape valid (h:mm:ss) rather than producing garbage.
        XCTAssertTrue(huge.contains(":"))
    }

    // MARK: - Color(hex:)

    /// Resolve a SwiftUI Color built from a 0xRRGGBB literal back to its byte channels via UIColor,
    /// confirming the shift/mask math in `Color(hex:)` (used for every brand + cover accent).
    private func channels(_ color: Color) -> (r: Int, g: Int, b: Int)? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return (Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }

    /// Assert the decoded channels match the expected bytes. A ±1 tolerance absorbs any tiny
    /// color-space rounding from the SwiftUI Color → UIColor round-trip while still proving the
    /// shift/mask in `Color(hex:)` put each byte in the right channel.
    private func assertChannels(_ color: Color, _ expected: (Int, Int, Int),
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let c = try XCTUnwrap(channels(color), file: file, line: line)
        XCTAssertLessThanOrEqual(abs(c.r - expected.0), 1, "red \(c.r) vs \(expected.0)", file: file, line: line)
        XCTAssertLessThanOrEqual(abs(c.g - expected.1), 1, "green \(c.g) vs \(expected.1)", file: file, line: line)
        XCTAssertLessThanOrEqual(abs(c.b - expected.2), 1, "blue \(c.b) vs \(expected.2)", file: file, line: line)
    }

    func testColorHexDecodesChannels() throws {
        try assertChannels(Color(hex: 0x65D1FF), (0x65, 0xD1, 0xFF))   // Brand.accent
    }

    func testColorHexPureChannelsAndBlack() throws {
        try assertChannels(Color(hex: 0x000000), (0, 0, 0))
        try assertChannels(Color(hex: 0xFF0000), (255, 0, 0))
        try assertChannels(Color(hex: 0x00FF00), (0, 255, 0))
        try assertChannels(Color(hex: 0x0000FF), (0, 0, 255))
    }

    func testBrandConstantsMatchTheirHexLiterals() throws {
        try assertChannels(Brand.accent, (0x65, 0xD1, 0xFF))
        try assertChannels(Brand.accent2, (0xB6, 0xF0, 0x9C))
    }

    // MARK: - launchArg

    func testLaunchArgReturnsNilForAbsentKey() {
        // The running test host carries no app launch args, so any app key is absent.
        XCTAssertNil(launchArg("definitely-not-a-launch-arg-\(UUID().uuidString)"))
    }

    func testLaunchArgRequiresExactKeyPrefix() {
        // A key that is a prefix of nothing present resolves to nil rather than a partial match.
        XCTAssertNil(launchArg("immersive"))
        XCTAssertNil(launchArg("cursor"))
    }

    // MARK: - readingFont resolution

    /// `readingFont` must always return a usable Font for every face/weight without crashing —
    /// including OpenDyslexic, which maps to a bundled PostScript name and degrades to the system
    /// font if the file is missing. We can't introspect the resolved face, but constructing one for
    /// every case exercises the weight-bucket branch and guards against a future crash there.
    func testReadingFontResolvesEveryFaceAndWeight() {
        let weights: [Font.Weight] = [.ultraLight, .light, .regular, .medium, .semibold, .bold, .heavy, .black]
        for family in ReadingFont.allCases {
            for w in weights {
                _ = readingFont(family, size: 44, weight: w)   // must not trap
            }
        }
    }

    func testReadingFontHandlesExtremeSizes() {
        // Sizes flow from `(50 or 44) * fontScale`; fontScale is always > 0. Tiny + large must be ok.
        _ = readingFont(.openDyslexic, size: 1, weight: .semibold)
        _ = readingFont(.serif, size: 400, weight: .regular)
        _ = readingFont(.system, size: 12, weight: .bold)
    }

    func testReadingFontCaseCoverageMatchesEnum() {
        // Guards against a new ReadingFont case being added without a resolver branch (the switch is
        // exhaustive, so this also documents the expected set the picker offers).
        XCTAssertEqual(Set(ReadingFont.allCases.map(\.rawValue)),
                       ["system", "serif", "openDyslexic"])
    }
}
