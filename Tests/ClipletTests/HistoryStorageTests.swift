import XCTest
import AppKit
@testable import Cliplet

final class HistoryStorageTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
    private func defaults() -> UserDefaults {
        let name = "ClipletTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }
    func testEveryRetentionPeriodUsesCalendarBoundary() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12)))
        let expected: [(HistoryRetention, Calendar.Component, Int)] = [
            (.day, .day, -1), (.week, .day, -7), (.month, .month, -1),
            (.threeMonths, .month, -3), (.halfYear, .month, -6), (.year, .year, -1)
        ]
        XCTAssertEqual(HistoryRetention.allCases.count, 7)
        for (period, component, amount) in expected {
            XCTAssertEqual(period.cutoff(now: now, calendar: calendar), calendar.date(byAdding: component, value: amount, to: now))
        }
        XCTAssertNil(HistoryRetention.never.cutoff(now: now))
        let march = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 31)))
        XCTAssertEqual(calendar.component(.day, from: HistoryRetention.month.cutoff(now: march, calendar: calendar)!), 29)
    }
    @MainActor func testDefaultPersistenceStartupExpiryAndProtectedItems() throws {
        let folder = try temporaryFolder()
        let prefs = defaults()
        let store = ClipboardStore(archiveURL: folder.appendingPathComponent("history.json"), monitor: false, defaults: prefs)
        XCTAssertEqual(store.retention, .month)
        store.retention = .never
        let now = Date()
        var old = Clip.sample("expired", source: "Test")
        old.createdAt = now.addingTimeInterval(-400 * 86400)
        var pin = Clip.sample("pinned", source: "Test")
        pin.createdAt = old.createdAt; pin.isPinned = true
        var board = Clip.sample("board", source: "Test")
        board.createdAt = old.createdAt; board.boardID = UUID()
        store.insert(old); store.insert(pin); store.insert(board)
        XCTAssertEqual(store.totalCount, 3)
        store.cleanupExpired(now: now)
        XCTAssertEqual(store.totalCount, 3)
        store.retention = .week
        XCTAssertEqual(store.totalCount, 2)
        XCTAssertEqual(Set(store.clips.map(\.id)), Set([pin.id, board.id]))
        store.retention = .never
        store.insert(old)
        prefs.set(HistoryRetention.month.rawValue, forKey: "historyRetention")
        let restored = ClipboardStore(archiveURL: folder.appendingPathComponent("history.json"), monitor: false, defaults: prefs)
        XCTAssertEqual(restored.retention, .month)
        XCTAssertEqual(restored.totalCount, 2)
        restored.pin(restored.clips.first { $0.id == pin.id }!)
        XCTAssertEqual(restored.totalCount, 1, "Removing protection immediately applies retention")
        restored.move(restored.clips[0], to: nil)
        XCTAssertEqual(restored.totalCount, 0)
        XCTAssertNil(restored.storageError)
    }
    @MainActor func testPagedMetadataFullSearchAndOffPageDedup() throws {
        let folder = try temporaryFolder()
        let prefs = defaults()
        prefs.set("never", forKey: "historyRetention")
        let db = try HistoryDatabase(url: folder.appendingPathComponent("history.sqlite"))
        let longText = String(repeating: "大段文本", count: 20000) + "unique-tail-needle"
        var first = Clip.sample(longText, source: "Test")
        first.isPinned = true
        first.boardID = UUID()
        first.createdAt = Date().addingTimeInterval(-10000)
        try db.upsert(first)
        try db.transaction {
            for i in 0..<325 { try db.upsert(.sample("record \(i)", source: "Test")) }
        }
        let store = ClipboardStore(archiveURL: folder.appendingPathComponent("history.json"), monitor: false, defaults: prefs)
        XCTAssertNil(store.storageError)
        XCTAssertEqual(store.totalCount, 326)
        XCTAssertEqual(store.clips.count, ClipboardStore.pageSize)
        XCTAssertTrue(store.clips.allSatisfy { $0.payload.isEmpty && $0.text.count <= 1600 && $0.isSummary == true })
        var ids = Set(store.clips.map(\.id))
        while store.hasNextPage {
            store.nextPage()
            XCTAssertLessThanOrEqual(store.clips.count, ClipboardStore.pageSize)
            ids.formUnion(store.clips.map(\.id))
        }
        XCTAssertEqual(ids.count, 326)
        store.query = "UNIQUE-tail-needle"
        XCTAssertEqual(store.totalCount, 1, "Search must include text beyond the preview and all pages")
        XCTAssertEqual(store.clips.first?.id, first.id)
        XCTAssertEqual(try XCTUnwrap(store.fullClip(store.clips[0])).text, longText)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        XCTAssertTrue(store.copy(store.clips[0], plain: true, pasteboard: pb))
        XCTAssertEqual(pb.string(forType: .string), longText)
        store.query = ""
        store.insert(.sample(longText, source: "New source"))
        XCTAssertEqual(store.totalCount, 326)
        XCTAssertEqual(store.clips.first?.id, first.id)
        XCTAssertEqual(store.clips.first?.boardID, first.boardID)
        XCTAssertEqual(store.clips.first?.isPinned, true)
        store.selection = "pinned"
        XCTAssertEqual(store.totalCount, 1)
        store.clearHistory()
        store.selection = "history"
        XCTAssertEqual(store.totalCount, 1)
        store.delete(store.clips[0])
        XCTAssertEqual(store.totalCount, 0)
    }
    @MainActor func testLegacyMigrationPreservesOriginalsAndBoards() throws {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent("history.json")
        let board = Pinboard(name: "保留", colorIndex: 2)
        var clip = Clip.sample(String(repeating: "引号\"、反斜线\\、括号 } ]，换行\n完整内容", count: 4000), source: "Test")
        clip.isPinned = true; clip.boardID = board.id
        let data = try JSONEncoder().encode(Archive(clips: [clip], boards: [board]))
        try data.write(to: url)
        let store = ClipboardStore(archiveURL: url, monitor: false, defaults: defaults())
        XCTAssertNil(store.storageError)
        XCTAssertEqual(store.boards, [board])
        XCTAssertEqual(store.fullClip(try XCTUnwrap(store.clips.first)), clip)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let restored = ClipboardStore(archiveURL: url, monitor: false, defaults: defaults())
        XCTAssertEqual(restored.totalCount, 1)
    }
    @MainActor func testPartialMigrationRollsBackAndRetainsInvalidArchive() throws {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent("history.json")
        let clip = Clip.sample("valid first record", source: "Test")
        let json = try String(decoding: JSONEncoder().encode(clip), as: UTF8.self)
        let data = Data("{\"version\":1,\"boards\":[],\"clips\":[\(json),BROKEN]}".utf8)
        try data.write(to: url)
        let store = ClipboardStore(archiveURL: url, monitor: false, defaults: defaults())
        XCTAssertNotNil(store.storageError)
        store.insert(.sample("must not overwrite", source: "Test"))
        XCTAssertEqual(try Data(contentsOf: url), data)
        let db = try HistoryDatabase(url: folder.appendingPathComponent("history.sqlite"))
        XCTAssertEqual(try db.page(query: "", selection: "history", kind: nil, offset: 0, limit: 40).count, 0)
    }
    @MainActor func testImageThumbnailAndOriginalCopyFromDatabase() throws {
        let folder = try temporaryFolder()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let clip = Clip(kind: .image, text: "", source: "Test", payload: [[Representation(type: NSPasteboard.PasteboardType.png.rawValue, data: png)]])
        let store = ClipboardStore(archiveURL: folder.appendingPathComponent("history.json"), monitor: false, defaults: defaults())
        store.insert(clip)
        let summary = try XCTUnwrap(store.clips.first)
        XCTAssertTrue(summary.payload.isEmpty)
        XCTAssertLessThanOrEqual(try XCTUnwrap(summary.image).size.width, 480)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        XCTAssertTrue(store.copy(summary, pasteboard: pb))
        XCTAssertEqual(pb.data(forType: .png), png)
        // Updating a board using an older card must preserve the latest pin state.
        store.pin(summary)
        store.move(summary, to: UUID())
        XCTAssertEqual(store.clips.first?.isPinned, true)
    }
    func testExactExpiryBoundaryAndRemovingBoardPreservesPins() throws {
        let db = try HistoryDatabase(url: temporaryFolder().appendingPathComponent("history.sqlite"))
        let cutoff = Date(timeIntervalSince1970: 10000)
        var expired = Clip.sample("boundary", source: "Test")
        expired.createdAt = cutoff
        var fresh = Clip.sample("fresh", source: "Test")
        fresh.createdAt = cutoff.addingTimeInterval(1)
        var pinned = Clip.sample("protected", source: "Test")
        pinned.createdAt = cutoff; pinned.isPinned = true; pinned.boardID = UUID()
        try db.upsert(expired); try db.upsert(fresh); try db.upsert(pinned)
        try db.deleteBoard(pinned.boardID!)
        try db.cleanup(before: cutoff)
        let page = try db.page(query: "", selection: "history", kind: nil, offset: 0, limit: 40)
        XCTAssertEqual(Set(page.clips.map(\.id)), Set([fresh.id, pinned.id]))
        XCTAssertNil(try db.full(pinned.id).boardID)
    }
    func testLargeProtectedPayloadsStayOutOfListMemory() throws {
        let db = try HistoryDatabase(url: temporaryFolder().appendingPathComponent("history.sqlite"))
        try db.transaction {
            for i in 0..<70 {
                var clip = Clip.sample("large \(i)", source: "Test")
                clip.payload = [[Representation(type: "public.rtf", data: Data(repeating: UInt8(i), count: 1024 * 1024))]]
                clip.isPinned = true
                try db.upsert(clip)
            }
        }
        let page = try db.page(query: "", selection: "pinned", kind: nil, offset: 0, limit: 40)
        XCTAssertEqual(page.count, 70)
        XCTAssertEqual(page.clips.count, 40)
        XCTAssertEqual(page.clips.reduce(0) { $0 + $1.byteCount }, 0)
        XCTAssertLessThan(try JSONEncoder().encode(page.clips).count, 100_000)
        XCTAssertEqual(try db.full(page.clips[0].id).byteCount, 1024 * 1024)
        let before = try FileManager.default.attributesOfItem(atPath: db.url.path)[.size] as! NSNumber
        try db.execute("DELETE FROM clips")
        let after = try FileManager.default.attributesOfItem(atPath: db.url.path)[.size] as! NSNumber
        XCTAssertLessThan(after.intValue, before.intValue / 2, "Cleanup returns free pages to the filesystem")
    }
}
