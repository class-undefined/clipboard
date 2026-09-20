import AppKit
import Combine

@MainActor
final class ClipboardStore: ObservableObject {
    @Published var clips: [Clip] = []
    @Published var boards: [Pinboard] = []
    @Published var query = "" { didSet { refreshPage(reset: true) } }
    @Published var selection = "history" { didSet { refreshPage(reset: true) } }
    @Published var kindFilter: ClipKind? { didSet { refreshPage(reset: true) } }
    @Published var selectedID: UUID?
    @Published private(set) var selectionScrollRequest = 0
    @Published private(set) var scrollToStartRequest = 0
    let didCopy = PassthroughSubject<Void, Never>()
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
    @Published var retention: HistoryRetention = .month {
        didSet {
            retentionDefaults.set(retention.rawValue, forKey: "historyRetention")
            cleanupExpired()
        }
    }

    // MARK: - Jev 智能推荐

    /// 推荐卡片的固定槽位 id。与真实条目 id 分开，避免 ScrollView 里出现重复标识。
    static let suggestionSlotID = UUID(uuidString: "C11F7E70-0000-4000-A000-000000000001")!

    @Published var jevEnabled = false {
        didSet { persist(jevEnabled, "jevEnabled"); if !jevEnabled { clearSuggestion() } }
    }
    @Published var jevProvider: JevProvider = .official {
        didSet { persist(jevProvider.rawValue, "jevProvider") }
    }
    @Published var jevBaseURL = JevClient.Configuration.officialBaseURL {
        didSet { persist(jevBaseURL, "jevBaseURL") }
    }
    @Published var jevModel = JevClient.Configuration.defaultModel {
        didSet { persist(jevModel, "jevModel") }
    }
    @Published var jevCandidateLimit = JevRequestBuilder.defaultCandidateLimit {
        didSet { persist(jevCandidateLimit, "jevCandidateLimit") }
    }
    @Published var jevThreshold = 0.6 {
        didSet { persist(jevThreshold, "jevThreshold") }
    }
    @Published var jevAutoPopover = true {
        didSet { persist(jevAutoPopover, "jevAutoPopover") }
    }
    @Published var jevPopoverSeconds = 10 {
        didSet { persist(jevPopoverSeconds, "jevPopoverSeconds") }
    }
    @Published var jevAutoOnFocus = false {
        didSet { persist(jevAutoOnFocus, "jevAutoOnFocus") }
    }
    @Published var jevIncludeFocusDetail = false {
        didSet { persist(jevIncludeFocusDetail, "jevIncludeFocusDetail") }
    }
    @Published var jevTriggerHotKey: HotKeyShortcut = .jevDefault {
        didSet { persist(try? JSONEncoder().encode(jevTriggerHotKey), "jevTriggerHotKey") }
    }
    /// API Key 只留在内存与加密文件里，不进 UserDefaults。
    /// 以下状态统一由 `ClipboardStore+Jev.swift` 维护。
    var jevAPIKey = ""
    @Published var hasJevAPIKey = false
    @Published var jevKeyError: String?
    @Published var jevStatus: String?
    @Published var jevRunning = false
    @Published var suggestion: JevSuggestion?
    /// 推荐条目在历史里的摘要，卡片与浮窗都只用这份轻量副本。
    @Published var suggestionClip: Clip?
    @Published var suggestionFocused = false
    static let pageSize = 40
    @Published private(set) var totalCount = 0
    @Published private(set) var pageOffset = 0
    var hasNextPage: Bool { pageOffset + clips.count < totalCount }
    var hasPreviousPage: Bool { pageOffset > 0 }
    let demo: Bool
    private let retentionDefaults: UserDefaults
    private let archiveURL: URL
    private let monitoredPasteboard: NSPasteboard
    private var lastChange: Int
    private var timer: Timer?
    private var cleanupTimer: Timer?
    private var database: HistoryDatabase?
    private var toastTask: Task<Void, Never>?
    private var canSave = true
    lazy var credentialStore = JevCredentialStore()
    var suggestionTask: Task<Void, Never>?
    var lastJevRequestAt: Date?
    var lastJevFingerprint: String?

    func persist(_ value: Any?, _ key: String) {
        retentionDefaults.set(value, forKey: key)
    }

    /// 排除列表同时用于记录与发送：排除的应用既不记录，也不会进入 Jev 候选。
    var excludedBundleIDs: Set<String> {
        Set(excludedApps.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init))
    }

    private static func loadHotKey() -> HotKeyShortcut {
        guard let data = UserDefaults.standard.data(forKey: "hotKey"),
              let shortcut = try? JSONDecoder().decode(HotKeyShortcut.self, from: data) else { return .default }
        return shortcut
    }

    init(demo: Bool = false, archiveURL: URL? = nil, monitor: Bool = true, pasteboard: NSPasteboard = .general, defaults: UserDefaults = .standard) {
        self.demo = demo
        retentionDefaults = defaults
        retention = HistoryRetention(rawValue: defaults.string(forKey: "historyRetention") ?? "") ?? .month
        jevEnabled = defaults.bool(forKey: "jevEnabled")
        jevProvider = JevProvider(rawValue: defaults.string(forKey: "jevProvider") ?? "") ?? .official
        jevBaseURL = defaults.string(forKey: "jevBaseURL") ?? JevClient.Configuration.officialBaseURL
        jevModel = defaults.string(forKey: "jevModel") ?? JevClient.Configuration.defaultModel
        jevAutoOnFocus = defaults.bool(forKey: "jevAutoOnFocus")
        jevIncludeFocusDetail = defaults.bool(forKey: "jevIncludeFocusDetail")
        if let data = defaults.data(forKey: "jevTriggerHotKey"),
           let value = try? JSONDecoder().decode(HotKeyShortcut.self, from: data) { jevTriggerHotKey = value }
        // 有默认值的项要先判断键是否存在，否则读到的 0 / false 会覆盖默认值。
        if defaults.object(forKey: "jevCandidateLimit") != nil {
            jevCandidateLimit = defaults.integer(forKey: "jevCandidateLimit")
        }
        if defaults.object(forKey: "jevThreshold") != nil {
            jevThreshold = defaults.double(forKey: "jevThreshold")
        }
        if defaults.object(forKey: "jevAutoPopover") != nil {
            jevAutoPopover = defaults.bool(forKey: "jevAutoPopover")
        }
        if defaults.object(forKey: "jevPopoverSeconds") != nil {
            jevPopoverSeconds = defaults.integer(forKey: "jevPopoverSeconds")
        }
        self.archiveURL = archiveURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cliplet/history.json")
        monitoredPasteboard = pasteboard
        lastChange = pasteboard.changeCount
        if demo { loadDemo() } else { load() }
        if !demo {
            cleanupExpired()
            cleanupTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.cleanupExpired() }
            }
        }
        if monitor && !demo {
            timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.capture() }
            }
        }
        loadJevCredential()
    }

    deinit {
        timer?.invalidate()
        cleanupTimer?.invalidate()
        toastTask?.cancel()
        suggestionTask?.cancel()
    }

    var filtered: [Clip] {
        if !demo { return clips }
        return clips.filter { clip in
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
        guard !excludedBundleIDs.contains(app?.bundleIdentifier ?? "") else { return }
        guard let clip = ClipboardReader.read(pb, source: app?.localizedName ?? "其他应用", bundleID: app?.bundleIdentifier) else { return }
        insert(clip)
        didCopy.send()
    }
    func insert(_ clip: Clip) {
        guard clip.byteCount <= 20 * 1024 * 1024 else { return }
        if !demo {
            guard perform({
                guard let database else { throw HistoryDatabase.Failure(message: "历史数据库不可用") }
                try database.upsert(clip)
                try expireInDatabase(now: Date())
            }) else { return }
            refreshPage(reset: true)
            resetCardPosition()
            return
        }
        var incoming = clip
        let hash = clip.fingerprint
        if let index = clips.firstIndex(where: { $0.fingerprint == hash }) {
            let old = clips.remove(at: index)
            incoming.id = old.id
            incoming.isPinned = old.isPinned
            incoming.boardID = old.boardID
        }
        clips.insert(incoming, at: 0)
        save()
        resetCardPosition()
    }
    private func resetCardPosition() {
        selectedID = filtered.first?.id
        // A repeated copy can keep the same ID, so publish an explicit scroll event.
        scrollToStartRequest &+= 1
    }
    @discardableResult
    func copy(_ clip: Clip, plain: Bool = false, pasteboard: NSPasteboard = .general) -> Bool {
        guard let clip = fullClip(clip) else { return false }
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
        if pb.name == monitoredPasteboard.name { lastChange = pb.changeCount }
        if success {
            promote(clip)
            didCopy.send()
        }
        notify(success ? "已复制，回到应用按 ⌘V 粘贴" : "复制失败，请重试")
        return success
    }
    private func promote(_ clip: Clip) {
        if demo {
            var used = clip
            used.createdAt = Date()
            insert(used)
        } else if perform({
            guard let database else { throw HistoryDatabase.Failure(message: "历史数据库不可用") }
            try database.markUsed(clip.id)
        }) {
            refreshPage(reset: true)
            resetCardPosition()
        }
    }
    func pin(_ clip: Clip) {
        if !demo {
            perform {
                guard let database else { return }
                var updated = try database.summary(clip.id)
                updated.isPinned.toggle()
                try database.updateMembership(updated)
                try expireInDatabase(now: Date())
            }
            refreshPage()
            return
        }
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[index].isPinned.toggle()
        save()
    }
    func move(_ clip: Clip, to board: UUID?) {
        if !demo {
            perform {
                guard let database else { return }
                var updated = try database.summary(clip.id)
                updated.boardID = board
                try database.updateMembership(updated)
                try expireInDatabase(now: Date())
            }
            refreshPage()
            return
        }
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[index].boardID = board
        save()
    }
    func delete(_ clip: Clip) {
        if !demo { perform { try database?.remove(clip.id) }; refreshPage(); return }
        clips.removeAll { $0.id == clip.id }
    }
    func clearHistory() {
        if !demo { perform { try database?.clearHistory() }; refreshPage(reset: true); return }
        clips.removeAll { !$0.isPinned && $0.boardID == nil }
    }
    func addBoard(_ name: String) {
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24))
        guard !clean.isEmpty else { return }
        let board = Pinboard(name: clean, colorIndex: boards.count % 5)
        if !demo, !perform({ try database?.saveBoards(boards + [board]) }) { return }
        boards.append(board)
        selection = board.id.uuidString
    }
    func deleteBoard(_ board: Pinboard) {
        if !demo {
            let remaining = boards.filter { $0.id != board.id }
            guard perform({
                try database?.transaction {
                    try database?.deleteBoard(board.id)
                    try database?.saveBoards(remaining)
                    try expireInDatabase(now: Date())
                }
            }) else { return }
            boards = remaining
            selection = "history"
            return
        }
        for i in clips.indices where clips[i].boardID == board.id { clips[i].boardID = nil }
        boards.removeAll { $0.id == board.id }
        selection = "history"
        save()
    }
    func step(_ delta: Int) {
        let list = filtered
        // 推荐槽位在卡片带最前面，方向键要能进得去也出得来。
        if hasSuggestionSlot {
            if suggestionFocused {
                guard delta > 0 else { return }
                suggestionFocused = false
                selectedID = list.first?.id
                selectionScrollRequest &+= 1
                return
            }
            if delta < 0, selectedID == list.first?.id {
                suggestionFocused = true
                selectionScrollRequest &+= 1
                return
            }
        }
        if !demo, delta > 0, selectedID == list.last?.id, hasNextPage { nextPage(); return }
        if !demo, delta < 0, selectedID == list.first?.id, hasPreviousPage {
            previousPage(); selectedID = clips.last?.id; selectionScrollRequest &+= 1; return
        }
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
        do {
            let db = try HistoryDatabase(url: archiveURL.deletingPathExtension().appendingPathExtension("sqlite"))
            try db.migrate(from: archiveURL)
            database = db
            boards = try db.boards()
            refreshPage(reset: true)
        } catch {
            canSave = false
            storageError = "历史读取失败，已保留原数据。本次记录暂不保存。\(error.localizedDescription)"
        }
    }
    @discardableResult
    private func perform(_ action: () throws -> Void) -> Bool {
        guard canSave else { return false }
        do { try action(); return true }
        catch { storageError = "历史操作失败：\(error.localizedDescription)"; return false }
    }
    func refreshPage(reset: Bool = false) {
        guard !demo, let database else { return }
        if reset { pageOffset = 0 }
        perform {
            var page = try database.page(query: query, selection: selection, kind: kindFilter, offset: pageOffset, limit: Self.pageSize)
            if page.clips.isEmpty && pageOffset > 0 {
                pageOffset = max(0, (max(1, page.count) - 1) / Self.pageSize * Self.pageSize)
                page = try database.page(query: query, selection: selection, kind: kindFilter, offset: pageOffset, limit: Self.pageSize)
            }
            totalCount = page.count
            if clips != page.clips { clips = page.clips }
            if !clips.contains(where: { $0.id == selectedID }) { selectedID = clips.first?.id }
        }
    }
    func nextPage() {
        guard hasNextPage else { return }
        pageOffset += Self.pageSize
        refreshPage()
        selectedID = clips.first?.id
        selectionScrollRequest &+= 1
    }
    func previousPage() {
        guard hasPreviousPage else { return }
        pageOffset = max(0, pageOffset - Self.pageSize)
        refreshPage()
        selectedID = clips.first?.id
        selectionScrollRequest &+= 1
    }
    /// Jev 候选来源：最近条目，不受面板当前筛选影响。
    func recentSummaries(limit: Int) -> [Clip] {
        guard let database else { return [] }
        return (try? database.page(query: "", selection: "history", kind: nil,
                                   offset: 0, limit: limit))?.clips ?? []
    }
    func fullClip(_ clip: Clip) -> Clip? {
        guard clip.isSummary == true else { return clip }
        do {
            guard let database else { throw HistoryDatabase.Failure(message: "历史数据库不可用") }
            return try database.full(clip.id)
        } catch { storageError = "无法读取内容：\(error.localizedDescription)"; return nil }
    }
    private func expireInDatabase(now: Date) throws {
        if let cutoff = retention.cutoff(now: now) { try database?.cleanup(before: cutoff) }
    }
    func cleanupExpired(now: Date = Date()) {
        guard !demo else { return }
        perform { try expireInDatabase(now: now) }
        refreshPage()
    }
    private func save() {
        guard !demo else { return }
        perform { try database?.saveBoards(boards) }
    }
    // SQLite commits each mutation before returning; there is no pending whole-archive save.
    func flush() {}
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
        if CommandLine.arguments.contains("--demo-suggestion") { loadDemoSuggestion() }
    }
}
