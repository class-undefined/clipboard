import AppKit

/// Jev 推荐的编排：取候选、发请求、门控、维护可选列表。
/// 判定规则都在这里，`JevClient` 只负责传输。
extension ClipboardStore {
    /// 指纹没变时复用上一次结果的时间窗。连按两次快捷键不该重复计费。
    static let jevReuseInterval: TimeInterval = 30

    var effectiveBaseURL: String {
        jevProvider == .official ? JevClient.Configuration.officialBaseURL : jevBaseURL
    }

    // MARK: - 派生状态

    /// 浮窗与菜单栏图标共用的唯一真相：三种终态之外没有第四种「什么都没有」。
    var jevOutcome: JevOutcome? {
        if jevRunning { return .running }
        if let suggestion { return .suggested(suggestion) }
        if let jevStatus { return .declined(jevStatus) }
        return nil
    }

    var suggestionClip: Clip? {
        guard let suggestion else { return nil }
        return suggestionClips[suggestion.clipID]
    }

    /// 首选在前、备选按概率降序，且都已经配上本地条目。
    /// 备选没有做过敏感度判定，一律按 `JevGating.fallbackLevel` 掩码——宁可多掩码。
    var jevChoices: [JevChoice] {
        guard let suggestion else { return [] }
        var choices: [JevChoice] = []
        if let clip = suggestionClips[suggestion.clipID] {
            choices.append(JevChoice(clip: clip, level: suggestion.sensitivity,
                                     probability: suggestion.confidence, isTop: true))
        }
        for alternative in suggestion.alternatives {
            guard let clip = suggestionClips[alternative.clipID] else { continue }
            choices.append(JevChoice(clip: clip, level: JevGating.fallbackLevel,
                                     probability: alternative.probability, isTop: false))
        }
        return choices
    }

    /// 卡片底部的 ⌘n 序号。主面板不再有推荐槽位，所以从 ⌘1 起。
    func shortcutNumber(forStripIndex index: Int) -> Int? {
        let number = index + 1
        return number <= 9 ? number : nil
    }

    func numberedClip(_ number: Int) -> Clip? {
        guard number >= 1 else { return nil }
        let index = number - 1
        return filtered.indices.contains(index) ? filtered[index] : nil
    }

    // MARK: - 演示

    /// `--demo --demo-suggestion` 下塞一条假推荐，用来在设计评审时看浮窗。
    /// 真实推荐要连服务、要凭据，没法复现，所以留一个纯本地的入口。
    func loadDemoSuggestion() {
        guard let target = clips.first(where: { $0.kind == .code }) ?? clips.first else { return }
        let others = clips.filter { $0.id != target.id }.prefix(3)
        let alternatives = others.enumerated().map { index, clip in
            JevAlternative(clipID: clip.id, title: clip.title, kind: clip.kind,
                           source: clip.source, probability: [0.11, 0.06, 0.03][index])
        }
        suggestion = JevSuggestion(
            clipID: target.id,
            title: target.title,
            kind: target.kind,
            source: target.source,
            confidence: 0.87,
            probabilities: ["clip_\(target.id.uuidString.prefix(4))": 0.87],
            sensitivity: .personal,
            sensitivityConfidence: 0.72,
            targetApp: "Xcode",
            createdAt: Date(),
            alternatives: alternatives
        )
        suggestionClips = Dictionary(uniqueKeysWithValues: clips.map { ($0.id, $0) })
        jevStatus = "推荐「\(target.title)」，置信度 87%"
        didChangeJevState.send()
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

    /// 用户明确要求的推断。每一条提前返回的分支都会写下 `jevStatus`，
    /// 所以调用方读完 `jevOutcome` 一定拿得到「加载中 / 有推荐 / 为什么没有推荐」。
    ///
    /// `force` 为真时跳过指纹复用，用于「重问」这类明确的重新推断请求。
    func requestSuggestion(force: Bool = false) {
        guard !demo else { return }
        guard jevEnabled else {
            jevStatus = "Jev 未启用，请在设置里开启"
            didChangeJevState.send()
            return
        }
        guard !paused else {
            jevStatus = "已暂停记录，Jev 不会读取剪切板"
            didChangeJevState.send()
            return
        }
        guard hasJevAPIKey else {
            jevStatus = JevError.notConfigured.localizedDescription
            didChangeJevState.send()
            return
        }
        guard !jevRunning else { return }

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

        let context = AppContextReader.context(for: NSWorkspace.shared.frontmostApplication,
                                               includeFocusDetail: jevIncludeFocusDetail)
        let fingerprint = JevRequestBuilder.fingerprint(context: context, candidates: candidates)
        if !force, fingerprint == lastJevFingerprint, suggestion != nil,
           let last = lastJevRequestAt, Date().timeIntervalSince(last) < Self.jevReuseInterval {
            // 场景与候选都没变，复用上一次的结果，别为同一个问题付两次钱。
            didChangeJevState.send()
            return
        }

        suggestionTask?.cancel()
        jevRunning = true
        lastJevRequestAt = Date()
        lastJevFingerprint = fingerprint
        didChangeJevState.send()
        let client = JevClient(configuration: JevClient.Configuration(baseURL: effectiveBaseURL,
                                                                    apiKey: jevAPIKey,
                                                                    model: jevModel))
        let threshold = jevThreshold
        suggestionTask = Task { [weak self] in
            do {
                let decision = try await client.suggest(context: context, candidates: candidates,
                                                        threshold: threshold)
                guard !Task.isCancelled else { return }
                self?.apply(decision, summaries: summaries)
            } catch {
                guard !Task.isCancelled else { return }
                self?.applyFailure(error)
            }
        }
    }

    private func apply(_ decision: JevDecision, summaries: [Clip]) {
        jevRunning = false
        jevStatus = decision.summary
        guard let value = decision.suggestion else {
            clearSuggestion()
            return
        }
        suggestion = value
        // 备选也能被选中粘贴，所以摘要要覆盖到每一条候选。
        suggestionClips = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0) })
        didChangeJevState.send()
    }

    private func applyFailure(_ error: Error) {
        jevRunning = false
        jevStatus = error.localizedDescription
        if case JevError.unauthorized = error {
            clearSuggestion()
            jevKeyError = error.localizedDescription
        }
        didChangeJevState.send()
    }

    func clearSuggestion() {
        suggestion = nil
        suggestionClips = [:]
        didChangeJevState.send()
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
