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

    @MainActor func testNewCopyResetsPageSelectionAndRepeatedCopyRequestsScroll() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ClipboardStore(archiveURL: folder.appendingPathComponent("history.json"), monitor: false)
        for i in 0..<(ClipboardStore.pageSize + 2) {
            store.insert(.sample("record \(i)", source: "Test"))
        }
        store.nextPage()
        XCTAssertGreaterThan(store.pageOffset, 0)
        let before = store.scrollToStartRequest
        let newest = Clip.sample("newest copy", source: "Test")
        store.insert(newest)
        XCTAssertNil(store.storageError)
        XCTAssertEqual(store.pageOffset, 0)
        XCTAssertEqual(store.selectedID, newest.id)
        XCTAssertEqual(store.scrollToStartRequest, before + 1)

        // Scroll can move while selection stays on the first card. Dedup must still reset it.
        store.insert(.sample("newest copy", source: "Test"))
        XCTAssertEqual(store.selectedID, newest.id)
        XCTAssertEqual(store.scrollToStartRequest, before + 2)
        store.selectedID = store.clips.last?.id
        XCTAssertEqual(store.scrollToStartRequest, before + 2, "Hover selection must not reset scroll")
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
