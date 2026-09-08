import XCTest
import AppKit
import Combine
@testable import Cliplet

final class CopyBehaviorTests: XCTestCase {
    @MainActor func testReusePromotesAcrossPagesAndPersistsWithoutChangingRichPayload() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appendingPathComponent("history.json")
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let store = ClipboardStore(archiveURL: archive, monitor: false, pasteboard: pb)
        var older = Clip.sample("original text", source: "Original app")
        older.createdAt = Date().addingTimeInterval(-100)
        older.payload[0].append(Representation(type: NSPasteboard.PasteboardType.html.rawValue, data: Data("<b>original text</b>".utf8)))
        store.insert(older)
        store.pin(older)
        let board = UUID()
        store.move(older, to: board)
        for i in 0..<ClipboardStore.pageSize { store.insert(.sample("newer \(i)", source: "Test")) }
        store.nextPage()
        let selected = try XCTUnwrap(store.clips.first)
        XCTAssertEqual(selected.id, older.id)
        let scrollBefore = store.scrollToStartRequest
        var events = 0
        let observer = store.didCopy.sink { events += 1 }
        defer { observer.cancel() }
        XCTAssertTrue(store.copy(selected, pasteboard: pb))
        XCTAssertEqual(store.pageOffset, 0)
        XCTAssertEqual(store.clips.first?.id, older.id)
        XCTAssertEqual(store.selectedID, older.id)
        XCTAssertEqual(store.scrollToStartRequest, scrollBefore + 1)
        XCTAssertEqual(pb.string(forType: .string), older.text)
        XCTAssertEqual(pb.string(forType: .html), "<b>original text</b>")
        let count = pb.changeCount
        store.capture()
        XCTAssertEqual(events, 1, "Restored content must not trigger duplicate feedback")
        XCTAssertEqual(pb.changeCount, count, "Monitoring must leave the selected content on the pasteboard")
        XCTAssertTrue(store.copy(selected, plain: true, pasteboard: pb))
        XCTAssertEqual(events, 2, "Repeated use must also trigger feedback")
        XCTAssertEqual(store.scrollToStartRequest, scrollBefore + 2)
        XCTAssertNil(pb.string(forType: .html))
        let reopened = ClipboardStore(archiveURL: archive, monitor: false)
        let first = try XCTUnwrap(reopened.clips.first)
        XCTAssertEqual(first.id, older.id)
        XCTAssertTrue(first.isPinned)
        XCTAssertEqual(first.boardID, board)
        XCTAssertEqual(first.source, older.source)
        XCTAssertGreaterThan(first.createdAt, older.createdAt)
        let full = try XCTUnwrap(reopened.fullClip(first))
        XCTAssertEqual(full.createdAt, first.createdAt)
        XCTAssertEqual(full.payload, older.payload, "Plain copy must preserve rich history for later reuse")
    }

    @MainActor func testEveryExternalCopyIncludingDuplicateEmitsFeedbackButIgnoredCopiesDoNot() {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let store = ClipboardStore(demo: true, monitor: false, pasteboard: pb)
        store.clips = []
        var events = 0
        let observer = store.didCopy.sink { events += 1 }
        defer { observer.cancel() }
        for _ in 0..<2 {
            pb.clearContents()
            pb.setString("repeated", forType: .string)
            store.capture()
        }
        XCTAssertEqual(events, 2)
        XCTAssertEqual(store.clips.count, 1)
        store.capture()
        XCTAssertEqual(events, 2)
        let concealed = NSPasteboardItem()
        concealed.setString("secret", forType: .string)
        concealed.setString("1", forType: .init("org.nspasteboard.ConcealedType"))
        pb.clearContents()
        pb.writeObjects([concealed])
        store.capture()
        XCTAssertEqual(events, 2)
        store.paused = true
        pb.clearContents()
        pb.setString("paused", forType: .string)
        store.capture()
        XCTAssertEqual(events, 2)
    }

    @MainActor func testMissingFileDoesNotPromoteOrReplaceClipboardOrEmitFeedback() {
        let store = ClipboardStore(demo: true, monitor: false)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.setString("keep current", forType: .string)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let missing = Clip(kind: .file, text: "", source: "Finder", payload: [[
            Representation(type: NSPasteboard.PasteboardType.fileURL.rawValue, data: Data(url.absoluteString.utf8))
        ]])
        store.insert(missing)
        store.insert(.sample("newer", source: "Test"))
        let before = store.clips
        var events = 0
        let observer = store.didCopy.sink { events += 1 }
        defer { observer.cancel() }
        XCTAssertFalse(store.copy(missing, pasteboard: pb))
        XCTAssertEqual(store.clips, before)
        XCTAssertEqual(pb.string(forType: .string), "keep current")
        XCTAssertEqual(events, 0)
    }

    @MainActor func testImageFileThumbnailKeepsFileIdentityAndAllFileURLs() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 600,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let imageURL = folder.appendingPathComponent("photo.png")
        let textURL = folder.appendingPathComponent("notes.txt")
        try png.write(to: imageURL)
        try Data("notes".utf8).write(to: textURL)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.writeObjects([imageURL, textURL] as [NSURL])
        let file = try XCTUnwrap(ClipboardReader.read(pb, source: "Finder", bundleID: nil))
        XCTAssertEqual(file.kind, .file)
        XCTAssertNotNil(file.image, "Older file records without cached thumbnails must also preview")
        let store = ClipboardStore(archiveURL: folder.appendingPathComponent("history.json"), monitor: false)
        store.insert(file)
        let summary = try XCTUnwrap(store.clips.first)
        XCTAssertEqual(summary.kind, .file)
        XCTAssertEqual(summary.title, "photo.png")
        XCTAssertEqual(summary.fileCount, 2)
        XCTAssertTrue(summary.payload.isEmpty)
        XCTAssertLessThanOrEqual(try XCTUnwrap(summary.image).size.width, 480)
        XCTAssertTrue(store.copy(summary, pasteboard: pb))
        let restored = pb.readObjects(forClasses: [NSURL.self]) as? [URL]
        XCTAssertEqual(restored, [imageURL, textURL])
        XCTAssertNil(pb.data(forType: .png), "Preview data must never change file paste semantics")
        pb.clearContents()
        pb.setData(png, forType: .png)
        let image = try XCTUnwrap(ClipboardReader.read(pb, source: "Preview", bundleID: nil))
        XCTAssertEqual(image.kind, .image)
        XCTAssertTrue(image.fileURLs.isEmpty)
        XCTAssertNotEqual(image.fingerprint, file.fingerprint)
        XCTAssertNil(Clip.thumbnail(fileURL: textURL))
        try FileManager.default.removeItem(at: imageURL)
        XCTAssertNotNil(summary.image, "Cached file thumbnails remain visible if the source disappears")
        XCTAssertNil(file.image)
    }

    func testFileURLTakesPrecedenceOverEmbeddedImageRepresentation() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("file:///tmp/photo.png", forType: .fileURL)
        item.setData(Data([1, 2, 3]), forType: .png)
        pb.writeObjects([item])
        XCTAssertEqual(try XCTUnwrap(ClipboardReader.read(pb, source: "Test", bundleID: nil)).kind, .file)
    }
}
