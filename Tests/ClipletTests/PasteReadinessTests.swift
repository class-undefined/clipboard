import XCTest
import AppKit
@testable import Cliplet

final class PasteReadinessTests: XCTestCase {
    func testRequiresLiveForegroundTarget() {
        XCTAssertTrue(PasteReadiness.canSend(target: 100, frontmost: 100, terminated: false, modifiers: []))
        XCTAssertFalse(PasteReadiness.canSend(target: 100, frontmost: 200, terminated: false, modifiers: []))
        XCTAssertFalse(PasteReadiness.canSend(target: 100, frontmost: nil, terminated: false, modifiers: []))
        XCTAssertFalse(PasteReadiness.canSend(target: 100, frontmost: 100, terminated: true, modifiers: []))
    }
    func testWaitsForShortcutModifiersButAllowsCapsLock() {
        for flag: CGEventFlags in [.maskCommand, .maskShift, .maskControl, .maskAlternate] {
            XCTAssertFalse(PasteReadiness.canSend(target: 100, frontmost: 100, terminated: false, modifiers: flag))
        }
        XCTAssertTrue(PasteReadiness.canSend(target: 100, frontmost: 100, terminated: false, modifiers: .maskAlphaShift))
    }
}
