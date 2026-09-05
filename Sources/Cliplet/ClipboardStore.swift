import AppKit
import Combine

@MainActor
final class ClipboardStore: ObservableObject {
    @Published var clips: [Clip] = []
    @Published var boards: [Pinboard] = []
    @Published var query = ""
    @Published var selection = "history"
    @Published var kindFilter: ClipKind?
    @Published var selectedID: UUID?
    @Published private(set) var selectionScrollRequest = 0
    @Published var toast: String?
    @Published var paused = false {
        didSet { lastChange = monitoredPasteboard.changeCount }
    }
    @Published var storageError: String?
    @Published var shortcutError: String?
    @Published var hotKey: HotKeyShortcut = ClipboardStore.loadHotKey() {
        didSet {
            if let data = try? JSONEncoder().encode(hotKey) {
                UserDefaults.standard.set(data, forKey: "hotKey")
            }
        }
    }
    @Published var directPaste = UserDefaults.standard.bool(forKey: "directPaste") {
        didSet { UserDefaults.standard.set(directPaste, forKey: "directPaste") }
    }
    @Published var excludedApps = UserDefaults.standard.string(forKey: "excludedApps") ?? "com.1password.1password\ncom.agilebits.onepassword7\ncom.apple.Passwords\ncom.bitwarden.desktop" {
        didSet { UserDefaults.standard.set(excludedApps, forKey: "excludedApps") }
    }
    let demo: Bool
    private let archiveURL: URL
    private let monitoredPasteboard: NSPasteboard
    private var lastChange: Int
    private var timer: Timer?
    private var saveWork: DispatchWorkItem?
    private var toastTask: Task<Void, Never>?
    private let ioQueue = DispatchQueue(label: "com.cliplet.storage", qos: .utility)
    private var canSave = true

    private static func loadHotKey() -> HotKeyShortcut {
        guard let data = UserDefaults.standard.data(forKey: "hotKey"),
              let shortcut = try? JSONDecoder().decode(HotKeyShortcut.self, from: data) else { return .default }
        return shortcut
    }

    init(demo: Bool = false, archiveURL: URL? = nil, monitor: Bool = true, pasteboard: NSPasteboard = .general) {
        self.demo = demo
        self.archiveURL = archiveURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cliplet/history.json")
        monitoredPasteboard = pasteboard
        lastChange = pasteboard.changeCount
        if demo { loadDemo() } else { load() }
        if monitor && !demo {
            timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.capture() }
            }
        }
    }

    deinit {
        timer?.invalidate()
        saveWork?.cancel()
        toastTask?.cancel()
    }

    var filtered: [Clip] {
        clips.filter { clip in
            let boardMatches = selection == "history" || (selection == "pinned" ? clip.isPinned || clip.boardID != nil : clip.boardID?.uuidString == selection)
            return boardMatches && (kindFilter == nil || clip.kind == kindFilter) &&
                (query.isEmpty || "\(clip.text) \(clip.title) \(clip.source)".localizedCaseInsensitiveContains(query))
        }
    }
    var selected: Clip? { filtered.first(where: { $0.id == selectedID }) ?? filtered.first }
    func capture() {
        let pb = monitoredPasteboard
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        guard !paused else { return }
        let app = NSWorkspace.shared.frontmostApplication
        let excluded = excludedApps.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        guard !excluded.contains(app?.bundleIdentifier ?? "") else { return }
        guard let clip = ClipboardReader.read(pb, source: app?.localizedName ?? "其他应用", bundleID: app?.bundleIdentifier) else { return }
        insert(clip)
    }
    func insert(_ clip: Clip) {
        var incoming = clip
        let hash = clip.fingerprint
        if let index = clips.firstIndex(where: { $0.fingerprint == hash }) {
            let old = clips.remove(at: index)
            incoming.id = old.id
            incoming.isPinned = old.isPinned
            incoming.boardID = old.boardID
        }
        clips.insert(incoming, at: 0)
        while clips.count > 300 || clips.reduce(0, { $0 + $1.byteCount }) > 64 * 1024 * 1024 {
            guard let index = clips.lastIndex(where: { !$0.isPinned && $0.boardID == nil }) else { break }
            clips.remove(at: index)
        }
        save()
    }
    @discardableResult
    func copy(_ clip: Clip, plain: Bool = false, pasteboard: NSPasteboard = .general) -> Bool {
        if clip.kind == .file && clip.fileURLs.contains(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
            notify("原文件已移动或删除，无法复制")
            return false
        }
        let pb = pasteboard
        let items: [NSPasteboardItem]
        if plain && !clip.text.isEmpty {
            let item = NSPasteboardItem()
            item.setString(clip.text, forType: .string)
            items = [item]
        } else {
            items = clip.payload.map { reps in
                let item = NSPasteboardItem()
                for rep in reps { item.setData(rep.data, forType: .init(rep.type)) }
                return item
            }
        }
        guard !items.isEmpty else { return false }
        items[0].setString("1", forType: .init("com.cliplet.restored"))
        pb.clearContents()
        let success = pb.writeObjects(items)
        if pb.name == NSPasteboard.general.name { lastChange = pb.changeCount }
        notify(success ? "已复制，回到应用按 ⌘V 粘贴" : "复制失败，请重试")
        return success
    }
    func pin(_ clip: Clip) {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[index].isPinned.toggle()
        save()
    }
    func move(_ clip: Clip, to board: UUID?) {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[index].boardID = board
        save()
    }
    func delete(_ clip: Clip) { clips.removeAll { $0.id == clip.id }; save() }
    func clearHistory() { clips.removeAll { !$0.isPinned && $0.boardID == nil }; save() }
    func addBoard(_ name: String) {
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24))
        guard !clean.isEmpty else { return }
        let board = Pinboard(name: clean, colorIndex: boards.count % 5)
        boards.append(board)
        selection = board.id.uuidString
        save()
    }
    func deleteBoard(_ board: Pinboard) {
        for i in clips.indices where clips[i].boardID == board.id { clips[i].boardID = nil }
        boards.removeAll { $0.id == board.id }
        selection = "history"
        save()
    }
    func step(_ delta: Int) {
        let list = filtered
        guard !list.isEmpty else { return }
        let index = list.firstIndex(where: { $0.id == selectedID }) ?? 0
        selectedID = list[max(0, min(list.count - 1, index + delta))].id
        selectionScrollRequest &+= 1
    }
    func notify(_ message: String) {
        toastTask?.cancel()
        toast = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
    private func load() {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else { return }
        do {
            let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: archiveURL))
            guard archive.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            clips = archive.clips
            boards = archive.boards
        } catch {
            canSave = false
            storageError = "历史文件读取失败，已保留原文件。本次记录暂不保存。\(error.localizedDescription)"
        }
    }
    private func save() {
        guard !demo && canSave else { return }
        saveWork?.cancel()
        let archive = Archive(clips: clips, boards: boards)
        let url = archiveURL
        let work = DispatchWorkItem { [weak self] in
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(archive).write(to: url, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                Task { @MainActor [weak self] in self?.storageError = "无法保存历史：\(error.localizedDescription)" }
            }
        }
        saveWork = work
        ioQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }
    func flush() {
        saveWork?.cancel()
        guard !demo && canSave else { return }
        let archive = Archive(clips: clips, boards: boards)
        let url = archiveURL
        ioQueue.sync {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(archive).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch { storageError = "无法保存历史：\(error.localizedDescription)" }
        }
    }
    private func loadDemo() {
        boards = [Pinboard(name: "工作灵感", colorIndex: 0), Pinboard(name: "常用片段", colorIndex: 1)]
        clips = [
            .sample("好的想法，值得再复制一次。\n\n收集灵感、整理思绪，让每一次复制都有迹可循。\n\nLess searching. More creating.", source: "备忘录", bundle: "com.apple.Notes"),
            .sample("https://www.figma.com/community", source: "Safari", bundle: "com.apple.Safari"),
            .sample("const littleThings = {\n  ideas: 'worth keeping',\n  space: 'for creativity',\n  flow: true\n};\n\nexport default littleThings;", source: "Visual Studio Code", bundle: "com.microsoft.VSCode"),
            .sample("#ECA89B", source: "Figma"),
            .sample("让工作流，轻一点。\n\n01  捕捉一闪而过的灵感\n02  把常用内容放在手边\n03  专注于正在创造的事", source: "备忘录", bundle: "com.apple.Notes"),
            .sample("https://developer.apple.com/design/", source: "Safari", bundle: "com.apple.Safari")
        ]
        clips[0].isPinned = true
        clips[2].boardID = boards[1].id
        for i in clips.indices { clips[i].createdAt = Date().addingTimeInterval(Double(-i * 180 - 20)) }
        selectedID = clips.first?.id
    }
}
