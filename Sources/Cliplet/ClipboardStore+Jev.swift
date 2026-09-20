import AppKit

/// Jev 推荐的编排：取候选、发请求、门控、维护推荐槽位。
/// 判定规则都在这里，`JevClient` 只负责传输。
extension ClipboardStore {
    /// 自动触发之间的最小间隔，避免连续焦点变化打爆限流。
    static let jevMinimumInterval: TimeInterval = 8
    /// 面板打开时，缓存结果超过这个时长才重新请求。
    static let jevPanelRefreshInterval: TimeInterval = 30

    var effectiveBaseURL: String {
        jevProvider == .official ? JevClient.Configuration.officialBaseURL : jevBaseURL
    }

    // MARK: - 槽位状态

    var hasSuggestionSlot: Bool { suggestion != nil && suggestionClip != nil }

    /// 卡片带里要渲染的条目。推荐条目已经在最前面的槽位展示，不再重复出现。
    var cardStripClips: [Clip] {
        guard let suggestionClip else { return filtered }
        return filtered.filter { $0.id != suggestionClip.id }
    }

    /// 回车/取用当前高亮项：推荐槽位被选中时取推荐内容。
    var activeClip: Clip? {
        guard hasSuggestionSlot, suggestionFocused else { return selected }
        return suggestionClip
    }

    /// 卡片高亮用的 id。推荐槽位被选中时，普通卡片都不高亮。
    var highlightedClipID: UUID? {
        guard hasSuggestionSlot, suggestionFocused else { return selected?.id }
        return Self.suggestionSlotID
    }

    /// 滚动目标：推荐槽位有固定 id，和真实条目不会冲突。
    var focusedSlotID: UUID? {
        hasSuggestionSlot && suggestionFocused ? Self.suggestionSlotID : selectedID
    }

    /// 卡片底部的 ⌘n 序号。有推荐时从 ⌘2 开始。
    func shortcutNumber(forStripIndex index: Int) -> Int? {
        let number = index + (hasSuggestionSlot ? 2 : 1)
        return number <= 9 ? number : nil
    }

    /// ⌘1–9 的取用目标。有推荐时 ⌘1 就是推荐内容。
    func numberedClip(_ number: Int) -> Clip? {
        guard number >= 1 else { return nil }
        if hasSuggestionSlot {
            if number == 1 { return suggestionClip }
            let index = number - 2
            return filtered.indices.contains(index) ? filtered[index] : nil
        }
        let index = number - 1
        return filtered.indices.contains(index) ? filtered[index] : nil
    }

    // MARK: - 演示

    /// `--demo --demo-suggestion` 下塞一条假推荐。
    /// 真实推荐要连服务、要凭据，设计评审时没法复现，所以留一个纯本地的入口。
    /// 它不写 `lastJevFingerprint`，也不会被任何请求路径读到。
    func loadDemoSuggestion() {
        guard let target = clips.first(where: { $0.kind == .code }) ?? clips.first else { return }
        let sample = JevSuggestion(
            clipID: target.id,
            title: target.title,
            kind: target.kind,
            source: target.source,
            confidence: 0.87,
            probabilities: ["clip_\(target.id.uuidString.prefix(4))": 0.87],
            sensitivity: .personal,
            sensitivityConfidence: 0.72,
            targetApp: "Xcode",
            createdAt: Date()
        )
        suggestion = sample
        suggestionClip = target
        suggestionFocused = true
    }

    // MARK: - 凭据

    func loadJevCredential() {
        do {
            let value = try credentialStore.load() ?? ""
            jevAPIKey = value
            hasJevAPIKey = !value.isEmpty
            jevKeyError = nil
        } catch {
            // 解不开时不能当成「没配置」静默覆盖，要让用户看到并重新输入。
            jevAPIKey = ""
            hasJevAPIKey = false
            jevKeyError = error.localizedDescription
        }
    }

    @discardableResult
    func saveJevAPIKey(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                credentialStore.clear()
            } else {
                try credentialStore.save(trimmed)
            }
            jevAPIKey = trimmed
            hasJevAPIKey = !trimmed.isEmpty
            jevKeyError = nil
            return true
        } catch {
            jevKeyError = error.localizedDescription
            return false
        }
    }

    // MARK: - 推断

    func requestSuggestion(trigger: JevTrigger, target: NSRunningApplication? = nil) {
        guard jevEnabled, !demo, !paused else { return }
        guard hasJevAPIKey else {
            // 手动按下快捷键却什么都没发生是最难排查的失败，必须给出原因。
            if trigger == .manual {
                jevStatus = JevError.notConfigured.localizedDescription
                notify(JevError.notConfigured.localizedDescription)
            }
            return
        }
        if jevRunning, trigger != .manual { return }
        if trigger != .manual, let last = lastJevRequestAt,
           Date().timeIntervalSince(last) < Self.jevMinimumInterval { return }
        if trigger == .panelOpen, lastJevFingerprint != nil, let last = lastJevRequestAt,
           Date().timeIntervalSince(last) < Self.jevPanelRefreshInterval { return }

        let range = JevRequestBuilder.candidateLimitRange
        let limit = min(max(jevCandidateLimit, range.lowerBound), range.upperBound)
        let summaries = recentSummaries(limit: limit)
        guard !summaries.isEmpty else {
            jevStatus = "历史为空，暂时没有可推荐的内容"
            clearSuggestion()
            return
        }
        // 图片尺寸与文件列表只在完整 payload 里，候选构造需要先取回原始条目。
        let candidates = JevRequestBuilder.candidates(from: summaries.map { fullClip($0) ?? $0 },
                                                      limit: limit,
                                                      excludedBundleIDs: excludedBundleIDs)
        guard !candidates.isEmpty else {
            jevStatus = "候选内容都在排除列表中"
            clearSuggestion()
            return
        }

        let app = target ?? NSWorkspace.shared.frontmostApplication
        let context = AppContextReader.context(for: app, includeFocusDetail: jevIncludeFocusDetail)
        let fingerprint = JevRequestBuilder.fingerprint(context: context, candidates: candidates)
        if trigger == .panelOpen, fingerprint == lastJevFingerprint, suggestion != nil { return }

        suggestionTask?.cancel()
        jevRunning = true
        lastJevRequestAt = Date()
        lastJevFingerprint = fingerprint
        let client = JevClient(configuration: JevClient.Configuration(baseURL: effectiveBaseURL,
                                                                    apiKey: jevAPIKey,
                                                                    model: jevModel))
        let threshold = jevThreshold
        suggestionTask = Task { [weak self] in
            do {
                let decision = try await client.suggest(context: context, candidates: candidates,
                                                        threshold: threshold)
                guard !Task.isCancelled else { return }
                self?.apply(decision, summaries: summaries, trigger: trigger)
            } catch {
                guard !Task.isCancelled else { return }
                self?.applyFailure(error, trigger: trigger)
            }
        }
    }

    private func apply(_ decision: JevDecision, summaries: [Clip], trigger: JevTrigger) {
        jevRunning = false
        jevStatus = decision.summary
        guard let value = decision.suggestion else {
            clearSuggestion()
            return
        }
        suggestion = value
        suggestionClip = summaries.first { $0.id == value.clipID }
        suggestionFocused = true
    }

    private func applyFailure(_ error: Error, trigger: JevTrigger) {
        jevRunning = false
        let message = error.localizedDescription
        jevStatus = message
        if case JevError.unauthorized = error {
            clearSuggestion()
            jevKeyError = message
        }
        // 自动触发失败不打扰用户，只在底栏留一条状态。
        if trigger == .manual { notify(message) }
    }

    func clearSuggestion() {
        suggestion = nil
        suggestionClip = nil
        suggestionFocused = false
    }

    func dismissSuggestion() {
        clearSuggestion()
    }

    /// 设置页「测试连接」：拉一次模型列表，同时刷新密钥状态。
    func testJevConnection() async -> String {
        guard JevClient.Configuration(baseURL: effectiveBaseURL, apiKey: jevAPIKey,
                                      model: jevModel).isConfigured else {
            return JevError.notConfigured.localizedDescription
        }
        let client = JevClient(configuration: JevClient.Configuration(baseURL: effectiveBaseURL,
                                                                     apiKey: jevAPIKey,
                                                                     model: jevModel))
        do {
            let models = try await client.listModels()
            let names = models.map(\.name).prefix(6).joined(separator: "、")
            return names.isEmpty ? "连接成功" : "连接成功，可用模型：\(names)"
        } catch {
            return error.localizedDescription
        }
    }
}
