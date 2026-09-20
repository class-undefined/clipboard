import Foundation

/// 门控结果。全部判断都在代码里，Jev 只提供概率与等级。
struct JevDecision: Equatable {
    enum Outcome: Equatable {
        case suggested(JevSuggestion)
        /// 模型明确表示没有候选匹配。
        case uncertain
        /// 有答案但分布太散，不足以打扰用户。
        case lowConfidence(Double)
        /// 响应缺少关键答案，按不可用处理。
        case missingAnswer(String)
    }

    let outcome: Outcome
    let model: String
    let usage: JevUsage?

    var suggestion: JevSuggestion? {
        if case .suggested(let value) = outcome { return value }
        return nil
    }

    /// 设置页与底栏用的简短说明。
    var summary: String {
        switch outcome {
        case .suggested(let suggestion):
            return "推荐「\(suggestion.title)」，置信度 \(Int((suggestion.confidence * 100).rounded()))%"
        case .uncertain: return "Jev 认为没有合适的内容"
        case .lowConfidence(let value): return "置信度 \(Int((value * 100).rounded()))% 低于阈值，未推荐"
        case .missingAnswer(let key): return "响应缺少 \(key) 答案"
        }
    }
}

enum JevGating {
    /// 敏感度答案缺失或取值未知时的兜底等级。
    /// 宁可多掩码也不能把可能的敏感内容原样显示。
    static let fallbackLevel: MaskLevel = .personal

    static func evaluate(response: JevResponse,
                         candidates: [JevCandidate],
                         context: JevRequestBuilder.Context,
                         threshold: Double,
                         now: Date = Date()) -> JevDecision {
        guard case .choice(let pick, let probabilities, let confidence)? = response.answers[JevRequestBuilder.pickQuestion] else {
            return JevDecision(outcome: .missingAnswer(JevRequestBuilder.pickQuestion),
                               model: response.model, usage: response.usage)
        }
        guard pick != JevRequestBuilder.uncertainOption else {
            return JevDecision(outcome: .uncertain, model: response.model, usage: response.usage)
        }
        guard let candidate = candidates.first(where: { $0.id == pick }) else {
            return JevDecision(outcome: .missingAnswer("candidate \(pick)"),
                               model: response.model, usage: response.usage)
        }
        guard confidence >= threshold else {
            return JevDecision(outcome: .lowConfidence(confidence), model: response.model, usage: response.usage)
        }
        let sensitivity = sensitivity(for: candidate, in: response)
        let suggestion = JevSuggestion(clipID: candidate.clipID,
                                       title: candidate.title,
                                       kind: candidate.kind,
                                       source: candidate.source,
                                       confidence: confidence,
                                       probabilities: probabilities,
                                       sensitivity: sensitivity.level,
                                       sensitivityConfidence: sensitivity.confidence,
                                       targetApp: context.appName,
                                       createdAt: now,
                                       alternatives: alternatives(probabilities: probabilities,
                                                                  candidates: candidates,
                                                                  excluding: pick))
        return JevDecision(outcome: .suggested(suggestion), model: response.model, usage: response.usage)
    }

    /// 除首选外概率较高的候选，按概率降序。
    /// `uncertain` 不是候选，遍历 `candidates` 天然把它排除在外。
    static func alternatives(probabilities: [String: Double],
                             candidates: [JevCandidate],
                             excluding pick: String) -> [JevAlternative] {
        candidates
            .filter { $0.id != pick }
            .compactMap { candidate in
                guard let probability = probabilities[candidate.id] else { return nil }
                return JevAlternative(clipID: candidate.clipID, title: candidate.title,
                                      kind: candidate.kind, source: candidate.source,
                                      probability: probability)
            }
            .sorted { $0.probability > $1.probability }
    }

    private static func sensitivity(for candidate: JevCandidate,
                                    in response: JevResponse) -> (level: MaskLevel, confidence: Double) {
        guard case .choice(let choice, _, let confidence)? = response.answers[JevRequestBuilder.sensitivityQuestion(candidate.id)],
              let level = MaskLevel(rawValue: choice) else {
            return (fallbackLevel, 0)
        }
        return (level, confidence)
    }
}
