import XCTest
@testable import Cliplet

final class CopySoundLevelTests: XCTestCase {
    func testCompensationKeepsCombinedLevelConstant() {
        for output: Float in [-30, -24, -12, 0] {
            let gain = CopySoundLevel.gain(outputDecibels: output)
            let combined = output + 20 * log10(gain)
            XCTAssertEqual(combined, CopySoundLevel.targetDecibels, accuracy: 0.001)
        }
    }

    func testVeryQuietOutputDoesNotAmplifyOrOverflow() {
        for output: Float in [-31, -60, -.greatestFiniteMagnitude] {
            XCTAssertEqual(CopySoundLevel.gain(outputDecibels: output), 1)
        }
    }

    func testUnavailableOrInvalidLevelFallsBack() {
        for output: Float? in [nil, .nan, .infinity, -.infinity] {
            XCTAssertEqual(CopySoundLevel.gain(outputDecibels: output), CopySoundLevel.fallbackVolume)
        }
    }
}
