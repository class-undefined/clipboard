import XCTest
@testable import Cliplet

final class AccessibilityPermissionTests: XCTestCase {
    @MainActor func testRevokedOrMissingPermissionNeverShowsEnabled() {
        XCTAssertFalse(AccessibilityPermission.effectiveEnabled(requested: true, granted: false))
        XCTAssertFalse(AccessibilityPermission.effectiveEnabled(requested: false, granted: false))
        XCTAssertFalse(AccessibilityPermission.effectiveEnabled(requested: false, granted: true))
        XCTAssertTrue(AccessibilityPermission.effectiveEnabled(requested: true, granted: true))
    }
}
