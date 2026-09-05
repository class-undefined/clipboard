import XCTest
import AppKit
@testable import Cliplet

final class PreferencesTests: XCTestCase {
    @MainActor func testScrollFeedbackHidesAfterIdleAndRestartsDelay() async throws {
        let feedback = CardScrollFeedback()
        feedback.update(offset: 200, viewport: 500, content: 1000)
        XCTAssertTrue(feedback.visible)
        XCTAssertEqual(feedback.fraction, 0.4)
        XCTAssertEqual(feedback.proportion, 0.5)
        try await Task.sleep(for: .milliseconds(400))
        feedback.update(offset: 300, viewport: 500, content: 1000)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(feedback.visible)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(feedback.visible)
        feedback.update(offset: 0, viewport: 1000, content: 500)
        XCTAssertFalse(feedback.visible)
    }
    @MainActor func testWindowCentersOnSecondaryScreen() {
        let visible = NSRect(x: -1920, y: 80, width: 1920, height: 972)
        let size = NSSize(width: 588, height: 674)
        let origin = PreferencesWindowController.centeredOrigin(size: size, visible: visible)
        XCTAssertEqual(origin.x + size.width / 2, visible.midX)
        XCTAssertEqual(origin.y + size.height / 2, visible.midY)
    }
    @MainActor func testWheelClampsBothEdgesAndMovesInBothDirections() {
        XCTAssertEqual(HorizontalWheelBridge.WheelView.offset(current: 50, delta: -100, limit: 500), 150)
        XCTAssertEqual(HorizontalWheelBridge.WheelView.offset(current: 50, delta: 100, limit: 500), 0)
        XCTAssertEqual(HorizontalWheelBridge.WheelView.offset(current: 490, delta: -100, limit: 500), 500)
    }
    @MainActor func testAvatarFreshCacheExpiryAndOfflineFallback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("avatar.json")
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let data = bitmap.representation(using: .png, properties: [:])!
        let now = Date(timeIntervalSince1970: 1000000)
        var requests = 0
        let cache = AvatarCache(file: file) { requests += 1; return data }
        await cache.load(now: now)
        XCTAssertNotNil(cache.image)
        XCTAssertEqual(requests, 1)
        await cache.load(now: now.addingTimeInterval(60))
        XCTAssertEqual(requests, 1)
        await cache.load(now: now.addingTimeInterval(AvatarCache.lifetime))
        XCTAssertEqual(requests, 2)
        let offline = AvatarCache(file: file) { throw URLError(.notConnectedToInternet) }
        await offline.load(now: now.addingTimeInterval(AvatarCache.lifetime * 2))
        XCTAssertNotNil(offline.image)
        let entry = try JSONDecoder().decode(AvatarCache.Entry.self, from: Data(contentsOf: file))
        XCTAssertEqual(entry.fetchedAt, now.addingTimeInterval(AvatarCache.lifetime))
        let invalid = AvatarCache(file: file) { Data("invalid image".utf8) }
        await invalid.load(now: now.addingTimeInterval(AvatarCache.lifetime * 2))
        XCTAssertNotNil(invalid.image)
        let preserved = try JSONDecoder().decode(AvatarCache.Entry.self, from: Data(contentsOf: file))
        XCTAssertEqual(preserved.data, entry.data)
        XCTAssertEqual(preserved.fetchedAt, entry.fetchedAt)
    }
}
