import XCTest
import AppKit
import Combine
@testable import Cliplet

final class ClipletTests: XCTestCase {
    func testHotKeyDisplayAndCoding() throws {
        let shortcut = HotKeyShortcut(keyCode: 8,
                                      modifiers: HotKeyShortcut.control | HotKeyShortcut.option | HotKeyShortcut.shift | HotKeyShortcut.command,
                                      key: "C")
        XCTAssertEqual(shortcut.display, "⌃⌥⇧⌘C")
        XCTAssertEqual(try JSONDecoder().decode(HotKeyShortcut.self, from: JSONEncoder().encode(shortcut)), shortcut)
        XCTAssertEqual(HotKeyShortcut.default.display, "⇧⌘V")
    }

    @MainActor func testHotKeyPersistsInPreferences() async {
        let defaults = UserDefaults.standard
        let previous = defaults.data(forKey: "hotKey")
        defer {
            if let previous { defaults.set(previous, forKey: "hotKey") }
            else { defaults.removeObject(forKey: "hotKey") }
        }
        defaults.removeObject(forKey: "hotKey")
        let first = ClipboardStore(demo: true, monitor: false)
        XCTAssertEqual(first.hotKey, .default)
        let custom = HotKeyShortcut(keyCode: 8, modifiers: HotKeyShortcut.control | HotKeyShortcut.option, key: "C")
        first.hotKey = custom
        let restored = ClipboardStore(demo: true, monitor: false)
        XCTAssertEqual(restored.hotKey, custom)
    }

    @MainActor func testLiveMonitorPauseAndResume() async throws {
        let pb = NSPasteboard.withUniqueName()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { pb.releaseGlobally(); try? FileManager.default.removeItem(at: folder) }
        let store = ClipboardStore(archiveURL: folder.appendingPathComponent("history.json"), pasteboard: pb)
        let firstCapture = expectation(description: "Timer captures a new clipboard item")
        let firstObserver = store.$clips.filter { $0.first?.text == "captured by timer" }.prefix(1).sink { _ in firstCapture.fulfill() }
        defer { firstObserver.cancel() }
        pb.clearContents()
        XCTAssertTrue(pb.setString("captured by timer", forType: .string))
        await fulfillment(of: [firstCapture], timeout: 3)
        XCTAssertEqual(store.clips.first?.text, "captured by timer")
        store.paused = true
        pb.clearContents()
        XCTAssertTrue(pb.setString("private while paused", forType: .string))
        // Resuming before the next timer tick must still skip paused content.
        store.paused = false
        store.capture()
        XCTAssertEqual(store.clips.count, 1)
        let secondCapture = expectation(description: "Timer resumes capturing")
        let secondObserver = store.$clips.filter { $0.first?.text == "after resume" }.prefix(1).sink { _ in secondCapture.fulfill() }
        defer { secondObserver.cancel() }
        pb.clearContents()
        XCTAssertTrue(pb.setString("after resume", forType: .string))
        await fulfillment(of: [secondCapture], timeout: 3)
        XCTAssertEqual(store.clips.first?.text, "after resume")
        XCTAssertEqual(store.clips.count, 2)
        store.flush()
    }
    func testClassification() {
        XCTAssertEqual(ClipKind.classify("https://example.com/path?q=1"), .link)
        XCTAssertEqual(ClipKind.classify("https://example.com not a URL"), .text)
        XCTAssertEqual(ClipKind.classify("#ECA89B"), .color)
        XCTAssertEqual(ClipKind.classify("#ECA89B80"), .color)
        XCTAssertEqual(ClipKind.classify("#hello"), .text)
        XCTAssertEqual(ClipKind.classify("const x = {\n  value: 1\n};"), .code)
        XCTAssertEqual(ClipKind.classify("今天的灵感\n明天继续"), .text)
    }
    func testSensitivePayloadIsNeverCaptured() {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let publicItem = NSPasteboardItem()
        publicItem.setString("public", forType: .string)
        let secretItem = NSPasteboardItem()
        secretItem.setString("secret", forType: .string)
        secretItem.setString("1", forType: .init("org.nspasteboard.ConcealedType"))
        pb.writeObjects([publicItem, secretItem])
        XCTAssertNil(ClipboardReader.read(pb, source: "Test", bundleID: nil))
    }
    func testFileListRetainsEveryItem() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let urls = [URL(fileURLWithPath: "/tmp/first.txt"), URL(fileURLWithPath: "/tmp/second.txt")]
        pb.writeObjects(urls as [NSURL])
        let clip = try XCTUnwrap(ClipboardReader.read(pb, source: "Finder", bundleID: "com.apple.finder"))
        XCTAssertEqual(clip.kind, .file)
        XCTAssertEqual(clip.fileURLs, urls)
        XCTAssertEqual(clip.payload.count, 2)
    }
    func testOversizedPayloadIsSkipped() {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        XCTAssertTrue(pb.setData(Data(repeating: 65, count: 21 * 1024 * 1024), forType: .string))
        XCTAssertNil(ClipboardReader.read(pb, source: "Test", bundleID: nil))
    }
    @MainActor func testDedupPreservesPinAndBoard() async {
        let store = ClipboardStore(demo: true, monitor: false)
        store.clips = []
        let first = Clip.sample("same text", source: "Safari")
        store.insert(first)
        store.pin(first)
        let board = store.boards[0].id
        store.move(first, to: board)
        store.insert(.sample("same text", source: "Notes"))
        XCTAssertEqual(store.clips.count, 1)
        XCTAssertEqual(store.clips[0].id, first.id)
        XCTAssertTrue(store.clips[0].isPinned)
        XCTAssertEqual(store.clips[0].boardID, board)
        XCTAssertEqual(store.clips[0].source, "Notes")
    }
    @MainActor func testSearchFiltersAndClearPreserveSavedItems() async {
        let store = ClipboardStore(demo: true, monitor: false)
        store.query = "FIGMA"
        XCTAssertEqual(store.filtered.count, 2)
        store.kindFilter = .link
        XCTAssertEqual(store.filtered.count, 1)
        store.query = ""
        store.kindFilter = nil
        store.clearHistory()
        XCTAssertEqual(store.clips.count, 2)
        XCTAssertTrue(store.clips.allSatisfy { $0.isPinned || $0.boardID != nil })
    }
    @MainActor func testInsertionNoLongerEvictsAtLegacyCountLimit() async {
        let store = ClipboardStore(demo: true, monitor: false)
        store.clips = (0..<300).map { .sample("item \($0)", source: "Test") }
        store.clips[299].isPinned = true
        let pinnedID = store.clips[299].id
        store.insert(.sample("new", source: "Test"))
        XCTAssertEqual(store.clips.count, 301)
        XCTAssertEqual(store.clips.first?.text, "new")
        XCTAssertTrue(store.clips.contains { $0.id == pinnedID })
        XCTAssertTrue(store.clips.contains { $0.text == "item 298" })
    }
    @MainActor func testArchiveRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("history.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ClipboardStore(archiveURL: url, monitor: false)
        let clip = Clip.sample("持久保存 ✓", source: "Test")
        store.insert(clip)
        store.addBoard("灵感")
        store.move(clip, to: store.boards[0].id)
        store.flush()
        let restored = ClipboardStore(archiveURL: url, monitor: false)
        XCTAssertEqual(restored.clips, store.clips)
        XCTAssertEqual(restored.boards, store.boards)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.deletingPathExtension().appendingPathExtension("sqlite").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
    @MainActor func testRichTextAndPlainCopyRoundTrip() async throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("Hello", forType: .string)
        item.setString("<b>Hello</b>", forType: .html)
        pb.writeObjects([item])
        let clip = try XCTUnwrap(ClipboardReader.read(pb, source: "Test", bundleID: nil))
        let store = ClipboardStore(demo: true, monitor: false)
        XCTAssertTrue(store.copy(clip, pasteboard: pb))
        XCTAssertEqual(pb.string(forType: .html), "<b>Hello</b>")
        XCTAssertNil(ClipboardReader.read(pb, source: "Test", bundleID: nil), "Our own restored content must not be captured again")
        XCTAssertTrue(store.copy(clip, plain: true, pasteboard: pb))
        XCTAssertEqual(pb.string(forType: .string), "Hello")
        XCTAssertNil(pb.string(forType: .html))
    }
    @MainActor func testImageCopyRoundTrip() async throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        pb.setData(data, forType: .png)
        let clip = try XCTUnwrap(ClipboardReader.read(pb, source: "Test", bundleID: nil))
        XCTAssertEqual(clip.kind, .image)
        XCTAssertNotNil(clip.image)
        let store = ClipboardStore(demo: true, monitor: false)
        XCTAssertTrue(store.copy(clip, pasteboard: pb))
        XCTAssertEqual(pb.data(forType: .png), data)
    }
    @MainActor func testCorruptArchiveIsNotOverwritten() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        let original = Data("broken archive".utf8)
        try original.write(to: url)
        let store = ClipboardStore(archiveURL: url, monitor: false)
        XCTAssertNotNil(store.storageError)
        store.insert(.sample("new", source: "Test"))
        store.flush()
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
