import XCTest
import AppKit
@testable import Cliplet

final class PanelInteractionTests: XCTestCase {
    func testFullWidthOnSecondaryScreenWithSideDock() {
        let screen = NSRect(x: -2560, y: 120, width: 2560, height: 1440)
        let visible = NSRect(x: -2480, y: 120, width: 2480, height: 1412)
        let frame = PanelLayout.frame(screen: screen, visible: visible)
        XCTAssertEqual(frame.minX, screen.minX)
        XCTAssertEqual(frame.maxX, screen.maxX)
        XCTAssertEqual(frame.minY, visible.minY)
        XCTAssertTrue(visible.contains(NSPoint(x: visible.midX, y: frame.maxY)))
    }

    func testPanelAvoidsBottomDockAndFitsShortScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1280, height: 500)
        let visible = NSRect(x: 0, y: 80, width: 1280, height: 392)
        let frame = PanelLayout.frame(screen: screen, visible: visible)
        XCTAssertEqual(frame.minY, 80)
        XCTAssertEqual(frame.maxY, visible.maxY)
        XCTAssertEqual(frame.width, screen.width)
    }

    @MainActor func testPointerSelectionDoesNotRequestScrollButKeyboardDoes() async {
        let store = ClipboardStore(demo: true, monitor: false)
        store.selectedID = store.clips[2].id
        XCTAssertEqual(store.selected?.id, store.clips[2].id)
        XCTAssertEqual(store.selectionScrollRequest, 0)
        store.step(1)
        XCTAssertEqual(store.selected?.id, store.clips[3].id)
        XCTAssertEqual(store.selectionScrollRequest, 1)
    }
}
