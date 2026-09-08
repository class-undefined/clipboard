import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

struct HotKeyShortcut: Codable, Equatable {
    static let command: UInt8 = 1 << 0
    static let option: UInt8 = 1 << 1
    static let control: UInt8 = 1 << 2
    static let shift: UInt8 = 1 << 3
    static let `default` = HotKeyShortcut(keyCode: 9, modifiers: command | shift, key: "V")

    let keyCode: UInt32
    let modifiers: UInt8
    let key: String

    var display: String {
        var value = ""
        if modifiers & Self.control != 0 { value += "⌃" }
        if modifiers & Self.option != 0 { value += "⌥" }
        if modifiers & Self.shift != 0 { value += "⇧" }
        if modifiers & Self.command != 0 { value += "⌘" }
        return value + key
    }

    static func make(from event: NSEvent) -> HotKeyShortcut? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: UInt8 = 0
        if flags.contains(.command) { modifiers |= command }
        if flags.contains(.option) { modifiers |= option }
        if flags.contains(.control) { modifiers |= control }
        if flags.contains(.shift) { modifiers |= shift }
        guard modifiers != 0, let key = keyNames[UInt32(event.keyCode)] else { return nil }
        return HotKeyShortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers, key: key)
    }

    private static let keyNames: [UInt32: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2",
        20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8",
        29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 37: "L", 38: "J",
        39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".",
        49: "Space", 50: "`", 36: "↩", 48: "⇥", 51: "⌫", 53: "Esc",
        96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 103: "F11",
        109: "F10", 111: "F12", 118: "F4", 120: "F2", 122: "F1",
        115: "Home", 116: "PgUp", 117: "⌦", 119: "End", 121: "PgDn",
        123: "←", 124: "→", 125: "↓", 126: "↑"
    ]
}

enum ClipKind: String, Codable, CaseIterable, Identifiable {
    case text, link, code, image, file, color
    var id: String { rawValue }
    var label: String {
        switch self {
        case .text: return "文本"
        case .link: return "链接"
        case .code: return "代码"
        case .image: return "图片"
        case .file: return "文件"
        case .color: return "颜色"
        }
    }
    var symbol: String {
        switch self {
        case .text: return "text.alignleft"
        case .link: return "link"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo"
        case .file: return "doc"
        case .color: return "paintpalette"
        }
    }
    static func classify(_ text: String) -> ClipKind {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.range(of: "^#[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$", options: .regularExpression) != nil { return .color }
        if !value.contains(where: { $0.isWhitespace }), let url = URL(string: value),
           ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil { return .link }
        if value.contains("\n"), ["func ", "const ", "import ", "function ", "def ", "class ", "let ", "SELECT ", "</"].contains(where: value.contains) { return .code }
        return .text
    }
}

struct Representation: Codable, Equatable {
    let type: String
    let data: Data
}

struct Clip: Codable, Identifiable, Equatable {
    var id = UUID()
    var createdAt = Date()
    var kind: ClipKind
    var text: String
    var source: String
    var bundleID: String?
    var payload: [[Representation]]
    var isPinned = false
    var boardID: UUID?

    // Only database summaries carry these fields; original payloads stay on disk.
    var isSummary: Bool? = nil
    var previewTitle: String? = nil
    var previewFiles: [URL]? = nil
    var previewImage: Data? = nil
    var previewFileCount: Int? = nil
    var fileCount: Int { previewFileCount ?? fileURLs.count }

    var byteCount: Int { payload.flatMap { $0 }.reduce(0) { $0 + $1.data.count } }
    var fingerprint: String {
        var hash = SHA256()
        for item in payload {
            hash.update(data: Data("item\0".utf8))
            for rep in item.sorted(by: { $0.type < $1.type }) {
                hash.update(data: Data("\(rep.type)\0\(rep.data.count)\0".utf8))
                hash.update(data: rep.data)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    var title: String {
        if let previewTitle { return previewTitle }
        if kind == .image { return "复制的图片" }
        if kind == .file { return fileURLs.first?.lastPathComponent ?? "文件" }
        if kind == .link { return URL(string: text)?.host?.replacingOccurrences(of: "www.", with: "") ?? text }
        return String(text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)?.prefix(100) ?? "文本".prefix(100))
    }
    var fileURLs: [URL] {
        if let previewFiles { return previewFiles }
        return payload.flatMap { $0 }.filter { $0.type == NSPasteboard.PasteboardType.fileURL.rawValue }
            .compactMap { String(data: $0.data, encoding: .utf8) }.compactMap(URL.init(string:))
    }
    var image: NSImage? {
        if let previewImage { return NSImage(data: previewImage) }
        if kind == .file {
            return fileURLs.first.flatMap { Self.thumbnail(fileURL: $0, size: 480) }.flatMap(NSImage.init(data:))
        }
        guard kind == .image else { return nil }
        return payload.flatMap { $0 }.first { [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue].contains($0.type) }.flatMap { Self.thumbnail($0.data, size: 1600).flatMap(NSImage.init(data:)) }
    }
    static func thumbnail(_ data: Data, size: Int = 480) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return thumbnail(source: source, size: size)
    }
    static func thumbnail(fileURL: URL, size: Int = 480) -> Data? {
        guard fileURL.isFileURL,
              let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey]),
              values.isRegularFile == true, values.contentType?.conforms(to: .image) == true,
              let source = CGImageSourceCreateWithURL(fileURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return thumbnail(source: source, size: size)
    }
    private static func thumbnail(source: CGImageSource, size: Int) -> Data? {
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: size,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.75])
    }
    func summary() -> Clip {
        var result = self
        result.previewTitle = String(title.prefix(100))
        result.previewFiles = Array(fileURLs.prefix(3))
        result.previewFileCount = fileURLs.count
        if kind == .image, let data = payload.flatMap({ $0 }).first(where: {
            [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue].contains($0.type)
        })?.data { result.previewImage = Self.thumbnail(data) }
        if kind == .file, let url = fileURLs.first { result.previewImage = Self.thumbnail(fileURL: url) }
        result.text = String(text.prefix(1600))
        result.payload = []
        result.isSummary = true
        return result
    }
    static func sample(_ text: String, source: String, bundle: String? = nil) -> Clip {
        Clip(kind: .classify(text), text: text, source: source, bundleID: bundle,
             payload: [[Representation(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.utf8))]])
    }
}

struct Pinboard: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var colorIndex: Int
}

struct Archive: Codable {
    var version = 1
    var clips: [Clip] = []
    var boards: [Pinboard] = []
}

enum ClipboardReader {
    static let ignoredTypes: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword", "com.cliplet.restored"]
    static let supported: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff, .string, .rtf, .html, .URL]
    static func read(_ pasteboard: NSPasteboard, source: String, bundleID: String?) -> Clip? {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return nil }
        guard !items.contains(where: { !$0.types.map(\.rawValue).filter(ignoredTypes.contains).isEmpty }) else { return nil }
        var size = 0
        var payload: [[Representation]] = []
        for item in items {
            var reps: [Representation] = []
            for type in supported where item.types.contains(type) {
                // PNG and TIFF represent the same image; retain just one to limit storage.
                if type == .tiff && reps.contains(where: { $0.type == NSPasteboard.PasteboardType.png.rawValue }) { continue }
                guard let data = item.data(forType: type) else { continue }
                size += data.count
                guard size <= 20 * 1024 * 1024 else { return nil }
                reps.append(Representation(type: type.rawValue, data: data))
            }
            if !reps.isEmpty { payload.append(reps) }
        }
        guard !payload.isEmpty else { return nil }
        let types = Set(payload.flatMap { $0 }.map(\.type))
        let text = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL) ?? ""
        let kind: ClipKind = types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) ? .file :
            (!types.isDisjoint(with: [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue]) ? .image : .classify(text))
        return Clip(kind: kind, text: text, source: source, bundleID: bundleID, payload: payload)
    }
}
