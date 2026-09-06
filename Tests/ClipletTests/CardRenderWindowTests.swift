import XCTest
import SwiftUI
import AppKit
@testable import Cliplet

final class CardRenderWindowTests: XCTestCase {
    func testWindowCoversVisibleCardsAndHasFixedBoundAcrossLongScrolls() {
        for count in [0, 1, 6, 40, 100_000] {
            for viewport: CGFloat in [320, 748, 1000, 1440, 2560] {
                let content = max(0, CGFloat(count) * CardRenderWindow.stride - CardRenderWindow.spacing)
                let maxOffset = max(0, content - viewport)
                for fraction: CGFloat in [-1, 0, 0.0001, 0.2, 0.5, 0.9999, 1, 2] {
                    let offset = maxOffset * fraction
                    let range = CardRenderWindow.range(offset: offset, viewport: viewport, count: count)
                    XCTAssertGreaterThanOrEqual(range.lowerBound, 0)
                    XCTAssertLessThanOrEqual(range.upperBound, count)
                    XCTAssertLessThanOrEqual(range.count, Int(ceil(1.5 * viewport / CardRenderWindow.stride)) + 1)
                    let visibleStart = min(max(0, offset), maxOffset)
                    let first = max(0, Int(floor(visibleStart / CardRenderWindow.stride)))
                    let end = min(count, Int(ceil((visibleStart + viewport) / CardRenderWindow.stride)))
                    for index in first..<max(first, end) {
                        XCTAssertTrue(range.contains(index), "Visible card \(index) missing at offset \(offset), width \(viewport)")
                    }
                }
            }
        }
    }

    func testResizeAndInvalidGeometry() {
        XCTAssertTrue(CardRenderWindow.range(offset: 0, viewport: 0, count: 40).isEmpty)
        XCTAssertTrue(CardRenderWindow.range(offset: .nan, viewport: 1000, count: 40).isEmpty)
        XCTAssertEqual(CardRenderWindow.range(offset: 0, viewport: 1000, count: 40).count, 6)
        XCTAssertEqual(CardRenderWindow.range(offset: 0, viewport: 1440, count: 40).count, 9)
        let compact = CardRenderWindow.range(offset: 3000, viewport: 748, count: 40)
        let wide = CardRenderWindow.range(offset: 3000, viewport: 2560, count: 40)
        XCTAssertLessThan(compact.count, wide.count)
        XCTAssertEqual(CardRenderWindow.range(offset: 10000, viewport: 1000, count: 2), 0..<2)
    }

    @MainActor func testRealViewContentIsReleasedWhenLeavingWindow() async throws {
        let tracker = LifetimeTracker()
        let state = WindowState()
        let host = NSHostingView(rootView: TestStrip(state: state, tracker: tracker))
        host.frame = NSRect(x: 0, y: 0, width: 10400, height: 264)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        for offset: CGFloat in [0, 2500, 7000, 9400, 0] {
            state.range = CardRenderWindow.range(offset: offset, viewport: 1000, count: 40)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(tracker.live, Set(state.range), "Offscreen card state must be released, not retained after visiting")
            XCTAssertLessThanOrEqual(tracker.live.count, 6)
        }
        state.range = 0..<0
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(tracker.live.isEmpty)
    }
}

private final class LifetimeTracker {
    var live = Set<Int>()
}
private final class CardLifetime: ObservableObject {
    let index: Int
    let tracker: LifetimeTracker
    init(index: Int, tracker: LifetimeTracker) {
        self.index = index; self.tracker = tracker
        tracker.live.insert(index)
    }
    deinit { tracker.live.remove(index) }
}
private final class WindowState: ObservableObject {
    @Published var range = 0..<0
}
private struct TestCard: View {
    @StateObject private var lifetime: CardLifetime
    init(index: Int, tracker: LifetimeTracker) {
        _lifetime = StateObject(wrappedValue: CardLifetime(index: index, tracker: tracker))
    }
    var body: some View { Text("Card \(lifetime.index)") }
}
private struct TestStrip: View {
    @ObservedObject var state: WindowState
    let tracker: LifetimeTracker
    var body: some View {
        HStack(spacing: CardRenderWindow.spacing) {
            ForEach(0..<40) { index in
                WindowedCardSlot(active: state.range.contains(index), height: 264) {
                    TestCard(index: index, tracker: tracker)
                }.id(index)
            }
        }
    }
}
