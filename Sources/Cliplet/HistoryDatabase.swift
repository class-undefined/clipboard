import Foundation
import CSQLite

/// A bounded SQLite page cache; list queries never select the original payload.
final class HistoryDatabase {
    let url: URL
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    init(url: URL) throws {
        self.url = url
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            let error = failure()
            sqlite3_close(db); db = nil
            throw error
        }
        do {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            sqlite3_busy_timeout(db, 3000)
            try execute("PRAGMA auto_vacuum = FULL")
            try execute("PRAGMA mmap_size = 0")
            try execute("PRAGMA cache_size = -4096")
            try execute("PRAGMA temp_store = FILE")
            try execute("PRAGMA secure_delete = ON")
            try execute("CREATE TABLE IF NOT EXISTS clips (id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, created REAL NOT NULL, pinned INTEGER NOT NULL, board TEXT, kind TEXT NOT NULL, search TEXT NOT NULL, summary BLOB NOT NULL, original BLOB NOT NULL)")
            try execute("CREATE INDEX IF NOT EXISTS clips_date ON clips(created DESC, id DESC)")
            try execute("CREATE INDEX IF NOT EXISTS clips_fingerprint ON clips(fingerprint)")
            try execute("CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value BLOB NOT NULL)")
        } catch { sqlite3_close(db); db = nil; throw error }
    }
    deinit { sqlite3_close(db) }
    private func failure() -> Failure { Failure(message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开历史数据库") }
    private func statement(_ sql: String, _ values: [Any] = []) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure() }
        do {
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                let result: Int32
                switch value {
                case let value as String: result = sqlite3_bind_text(stmt, index, value, Int32(value.utf8.count), transient)
                case let value as Data:
                    result = value.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), transient) }
                case let value as Double: result = sqlite3_bind_double(stmt, index, value)
                case let value as Int: result = sqlite3_bind_int64(stmt, index, Int64(value))
                default: result = sqlite3_bind_null(stmt, index)
                }
                guard result == SQLITE_OK else { throw failure() }
            }
            return stmt
        } catch { sqlite3_finalize(stmt); throw error }
    }
    func execute(_ sql: String, _ values: [Any] = []) throws {
        let stmt = try statement(sql, values)
        defer { sqlite3_finalize(stmt) }
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW { result = sqlite3_step(stmt) }
        guard result == SQLITE_DONE else { throw failure() }
    }
    private func blobs(_ sql: String, _ values: [Any] = []) throws -> [Data] {
        let stmt = try statement(sql, values)
        defer { sqlite3_finalize(stmt) }
        var result: [Data] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                if let bytes = sqlite3_column_blob(stmt, 0) {
                    result.append(Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
                }
            case SQLITE_DONE: return result
            default: throw failure()
            }
        }
    }
    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try body(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }
    func upsert(_ clip: Clip, deduplicate: Bool = true) throws {
        var clip = clip
        let fingerprint = clip.fingerprint
        if deduplicate, let data = try blobs("SELECT summary FROM clips WHERE fingerprint = ? LIMIT 1", [fingerprint]).first {
            let old = try JSONDecoder().decode(Clip.self, from: data)
            clip.id = old.id
            clip.isPinned = old.isPinned
            clip.boardID = old.boardID
        }
        let encoder = JSONEncoder()
        try execute("INSERT OR REPLACE INTO clips VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", [
            clip.id.uuidString, fingerprint, clip.createdAt.timeIntervalSince1970, clip.isPinned ? 1 : 0,
            clip.boardID?.uuidString as Any? ?? NSNull(), clip.kind.rawValue,
            "\(clip.text) \(clip.title) \(clip.source)".folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current),
            try encoder.encode(clip.summary()), try encoder.encode(clip)
        ])
    }
    func summary(_ id: UUID) throws -> Clip {
        guard let data = try blobs("SELECT summary FROM clips WHERE id = ?", [id.uuidString]).first else {
            throw Failure(message: "内容已删除或过期")
        }
        return try JSONDecoder().decode(Clip.self, from: data)
    }
    func full(_ id: UUID) throws -> Clip {
        guard let data = try blobs("SELECT original FROM clips WHERE id = ?", [id.uuidString]).first else {
            throw Failure(message: "内容已删除或过期")
        }
        var clip = try JSONDecoder().decode(Clip.self, from: data)
        // Membership changes update the small summary without rewriting large payloads.
        let summary = try summary(id)
        clip.createdAt = summary.createdAt
        clip.isPinned = summary.isPinned
        clip.boardID = summary.boardID
        return clip
    }
    func markUsed(_ id: UUID, at date: Date = Date()) throws {
        var clip = try summary(id)
        clip.createdAt = date
        // Recency changes only rewrite metadata, preserving the original representations.
        try execute("UPDATE clips SET created = ?, summary = ? WHERE id = ?", [
            date.timeIntervalSince1970, try JSONEncoder().encode(clip), id.uuidString
        ])
    }
    func updateMembership(_ clip: Clip) throws {
        try execute("UPDATE clips SET pinned = ?, board = ?, summary = ? WHERE id = ?", [
            clip.isPinned ? 1 : 0, clip.boardID?.uuidString as Any? ?? NSNull(),
            try JSONEncoder().encode(clip.summaryIfNeeded), clip.id.uuidString
        ])
    }
    func page(query: String, selection: String, kind: ClipKind?, offset: Int, limit: Int) throws -> (clips: [Clip], count: Int) {
        var clauses = ["1 = 1"]
        var values: [Any] = []
        if selection == "pinned" { clauses.append("(pinned = 1 OR board IS NOT NULL)") }
        else if selection != "history" { clauses.append("board = ?"); values.append(selection) }
        if let kind { clauses.append("kind = ?"); values.append(kind.rawValue) }
        if !query.isEmpty {
            clauses.append("instr(search, ?) > 0")
            values.append(query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current))
        }
        let condition = clauses.joined(separator: " AND ")
        let stmt = try statement("SELECT count(*) FROM clips WHERE \(condition)", values)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw failure() }
        let count = Int(sqlite3_column_int64(stmt, 0))
        let rows = try blobs("SELECT summary FROM clips WHERE \(condition) ORDER BY created DESC, id DESC LIMIT ? OFFSET ?", values + [limit, offset])
        return (try rows.map { try JSONDecoder().decode(Clip.self, from: $0) }, count)
    }
    func remove(_ id: UUID) throws { try execute("DELETE FROM clips WHERE id = ?", [id.uuidString]) }
    func clearHistory() throws { try execute("DELETE FROM clips WHERE pinned = 0 AND board IS NULL") }
    func cleanup(before: Date) throws {
        try execute("DELETE FROM clips WHERE created <= ? AND pinned = 0 AND board IS NULL", [before.timeIntervalSince1970])
    }
    func boards() throws -> [Pinboard] {
        guard let data = try blobs("SELECT value FROM metadata WHERE key = 'boards'").first else { return [] }
        return try JSONDecoder().decode([Pinboard].self, from: data)
    }
    func saveBoards(_ boards: [Pinboard]) throws {
        try execute("INSERT OR REPLACE INTO metadata VALUES ('boards', ?)", [try JSONEncoder().encode(boards)])
    }
    func deleteBoard(_ id: UUID) throws {
        // Read and update only one summary at a time, even for very large boards.
        while let data = try blobs("SELECT summary FROM clips WHERE board = ? LIMIT 1", [id.uuidString]).first {
            var clip = try JSONDecoder().decode(Clip.self, from: data)
            clip.boardID = nil
            try updateMembership(clip)
        }
    }
    func migrate(from legacy: URL) throws {
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        if try blobs("SELECT value FROM metadata WHERE key = 'migrated'").isEmpty {
            try transaction {
                let reader = try LegacyArchiveReader(url: legacy)
                try reader.read(onClip: { try self.upsert($0, deduplicate: false) }, onBoards: { try self.saveBoards($0) })
                try execute("INSERT INTO metadata VALUES ('migrated', ?)", [Data([1])])
            }
        }
        // Only remove the old archive after the entire migration commits successfully.
        try FileManager.default.removeItem(at: legacy)
    }
}

private extension Clip {
    var summaryIfNeeded: Clip { isSummary == true ? self : summary() }
}

/// Incremental legacy JSON reader: at most one clip plus a 64 KB input buffer.
/// Invalid archives roll back the enclosing database transaction and remain untouched.
final class LegacyArchiveReader {
    private let handle: FileHandle
    private var buffer = Data()
    private var index = 0
    init(url: URL) throws { handle = try FileHandle(forReadingFrom: url) }
    deinit { try? handle.close() }
    private func peek() throws -> UInt8? {
        if index == buffer.count {
            buffer = try handle.read(upToCount: 65536) ?? Data()
            index = 0
        }
        return index < buffer.count ? buffer[index] : nil
    }
    private func take() throws -> UInt8? { let byte = try peek(); if byte != nil { index += 1 }; return byte }
    private func whitespace() throws { while let byte = try peek(), [9, 10, 13, 32].contains(byte) { _ = try take() } }
    private func expect(_ byte: UInt8) throws {
        try whitespace()
        guard try take() == byte else { throw CocoaError(.fileReadCorruptFile) }
    }
    private func value() throws -> Data {
        try whitespace()
        var data = Data()
        var depth = 0
        var quoted = false
        var escaped = false
        while let byte = try peek() {
            if !quoted && depth == 0 && !data.isEmpty && [44, 93, 125, 9, 10, 13, 32].contains(byte) { break }
            _ = try take()
            data.append(byte)
            guard data.count <= 128 * 1024 * 1024 else { throw HistoryDatabase.Failure(message: "旧记录单条超过迁移安全上限，原文件已保留") }
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false; if depth == 0 { break } }
            } else {
                if byte == 34 { quoted = true }
                else if byte == 123 || byte == 91 { depth += 1 }
                else if byte == 125 || byte == 93 { depth -= 1; if depth == 0 { break } }
            }
        }
        guard !data.isEmpty, !quoted, depth == 0 else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }
    func read(onClip: (Clip) throws -> Void, onBoards: ([Pinboard]) throws -> Void) throws {
        let decoder = JSONDecoder()
        var seen = Set<String>()
        try expect(123)
        while true {
            let key = try decoder.decode(String.self, from: value())
            guard seen.insert(key).inserted else { throw CocoaError(.fileReadCorruptFile) }
            try expect(58)
            if key == "clips" {
                try expect(91)
                try whitespace()
                if try peek() != 93 {
                    while true {
                        try autoreleasepool { try onClip(decoder.decode(Clip.self, from: value())) }
                        try whitespace()
                        if try peek() == 93 { break }
                        try expect(44)
                    }
                }
                try expect(93)
            } else if key == "boards" { try onBoards(decoder.decode([Pinboard].self, from: value())) }
            else if key == "version" {
                guard try decoder.decode(Int.self, from: value()) == 1 else { throw CocoaError(.fileReadCorruptFile) }
            } else { _ = try JSONSerialization.jsonObject(with: value(), options: .fragmentsAllowed) }
            try whitespace()
            if try peek() == 125 { break }
            try expect(44)
        }
        try expect(125)
        try whitespace()
        guard try peek() == nil, seen.isSuperset(of: ["version", "clips", "boards"]) else { throw CocoaError(.fileReadCorruptFile) }
    }
}
