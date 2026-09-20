import Foundation

/// TypeSafe `state` / `instructions` 允许 string、JSON 对象或数组。
/// 用显式枚举而不是 `Any`，保证编码结果可预测、可测试。
indirect enum JevValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JevValue])
    case object([String: JevValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([JevValue].self) { self = .array(value); return }
        if let value = try? container.decode([String: JevValue].self) { self = .object(value); return }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "不支持的 JSON 值")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    /// 便于构造 state 的简写。
    static func text(_ value: String) -> JevValue { .string(value) }
    static func int(_ value: Int) -> JevValue { .number(Double(value)) }
}

/// 三种问题类型。`criteria` 的形状随类型不同，因此手写编码。
enum JevQuestion: Encodable, Equatable {
    case noul(instructions: JevValue, criteria: NoulCriteria?)
    case choice(instructions: JevValue, criteria: [String: String?])
    case score(instructions: JevValue, criteria: [String])

    struct NoulCriteria: Encodable, Equatable {
        let yes: String
        let no: String
        enum CodingKeys: String, CodingKey {
            case yes = "true"
            case no = "false"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, instructions, criteria
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .noul(let instructions, let criteria):
            try container.encode("noul", forKey: .type)
            try container.encode(instructions, forKey: .instructions)
            try container.encodeIfPresent(criteria, forKey: .criteria)
        case .choice(let instructions, let criteria):
            try container.encode("choice", forKey: .type)
            try container.encode(instructions, forKey: .instructions)
            // 选项值允许为 null（该选项无需额外说明），用 JevValue 显式编码。
            try container.encode(criteria.mapValues { $0.map(JevValue.text) ?? .null }, forKey: .criteria)
        case .score(let instructions, let criteria):
            try container.encode("score", forKey: .type)
            try container.encode(instructions, forKey: .instructions)
            try container.encode(criteria, forKey: .criteria)
        }
    }
}

struct JevRequest: Encodable, Equatable {
    var state: JevValue
    var model: String
    var questions: [String: JevQuestion]
}

struct JevUsage: Decodable, Equatable {
    var inputTokens: Int
    var outputTokens: Int
    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
    }
}

/// 答案类型由响应里的 `type` 决定；`type` 与问题不匹配时解码失败。
enum JevAnswer: Decodable, Equatable {
    case noul(noul: Double)
    case choice(choice: String, probabilities: [String: Double], confidence: Double)
    case score(score: Double, legend: [String: String], probabilities: [String: Double], confidence: Double)

    private enum CodingKeys: String, CodingKey {
        case type, noul, choice, probabilities, confidence, score, legend
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "noul":
            self = .noul(noul: try container.decode(Double.self, forKey: .noul))
        case "choice":
            self = .choice(choice: try container.decode(String.self, forKey: .choice),
                           probabilities: try container.decode([String: Double].self, forKey: .probabilities),
                           confidence: try container.decode(Double.self, forKey: .confidence))
        case "score":
            self = .score(score: try container.decode(Double.self, forKey: .score),
                          legend: try container.decode([String: String].self, forKey: .legend),
                          probabilities: try container.decode([String: Double].self, forKey: .probabilities),
                          confidence: try container.decode(Double.self, forKey: .confidence))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "未知答案类型 \(type)")
        }
    }
}

struct JevResponse: Decodable, Equatable {
    var model: String
    var answers: [String: JevAnswer]
    var usage: JevUsage?
}

/// `GET /v1/models` 返回的模型条目。
struct JevModelCard: Decodable, Equatable {
    var name: String
    var description: String?
    var releaseDate: String?
    enum CodingKeys: String, CodingKey {
        case name, description
        case releaseDate = "release_date"
    }
}

struct JevModelList: Decodable, Equatable {
    var models: [JevModelCard]
}

/// 敏感度等级。Jev 只负责判断等级，掩码强度由代码映射。
enum MaskLevel: String, CaseIterable, Codable {
    case `public`
    case personal
    case credential
    case financial

    var label: String {
        switch self {
        case .public: return "公开"
        case .personal: return "个人隐私"
        case .credential: return "凭据密钥"
        case .financial: return "财务信息"
        }
    }

    var needsMasking: Bool { self != .public }
}

/// 没被选中、但概率可观的候选。浮窗把它们列出来让用户改选。
struct JevAlternative: Identifiable, Equatable {
    let clipID: UUID
    let title: String
    let kind: ClipKind
    let source: String
    let probability: Double
    var id: UUID { clipID }
}

/// 一条已经过门控、可以展示的推荐。
struct JevSuggestion: Identifiable, Equatable {
    let clipID: UUID
    /// 被推荐条目的展示信息，取自候选摘要。
    let title: String
    let kind: ClipKind
    let source: String
    let confidence: Double
    let probabilities: [String: Double]
    let sensitivity: MaskLevel
    let sensitivityConfidence: Double
    let targetApp: String
    let createdAt: Date
    /// 其余候选，按概率降序。模型本来就返回整条分布，之前被丢掉了。
    var alternatives: [JevAlternative] = []
    var id: UUID { clipID }

    /// 置信度分档，用于文案与是否自动弹出。
    var isHighConfidence: Bool { confidence >= 0.8 }
}

/// 浮窗里可选的一项：首选或备选，已经和本地条目配好对。
/// 备选没有做过敏感度判定，`level` 由调用方按 `JevGating.fallbackLevel` 兜底。
struct JevChoice: Identifiable, Equatable {
    let clip: Clip
    let level: MaskLevel
    let probability: Double
    let isTop: Bool
    var id: UUID { clip.id }
}

/// 一次推断的三种终态。手动触发后必然落在其中之一：
/// 「按下快捷键什么都没发生」是最难排查的失败，所以这里没有第四种「什么都没有」。
enum JevOutcome: Equatable {
    case running
    case suggested(JevSuggestion)
    /// 没有推荐或请求失败，附上给用户看的原因。
    case declined(String)
}

/// 面向用户的中文错误，网络与解码失败都归一到这里。
enum JevError: LocalizedError, Equatable {
    case notConfigured
    case invalidURL(String)
    case unauthorized
    case invalidRequest(String)
    case rateLimited(retryAfter: TimeInterval?)
    case overloaded
    case server(status: Int)
    case transport(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "尚未配置 Jev 服务地址或 API Key"
        case .invalidURL(let value): return "服务地址无效：\(value)"
        case .unauthorized: return "API Key 无效或已过期，请在设置中检查"
        case .invalidRequest(let detail): return "请求被拒绝：\(detail)"
        case .rateLimited(let retryAfter):
            if let retryAfter { return "请求过于频繁，请 \(Int(retryAfter.rounded())) 秒后重试" }
            return "请求过于频繁，请稍后重试"
        case .overloaded: return "Jev 服务繁忙，请稍后重试"
        case .server(let status): return "服务返回错误（HTTP \(status)）"
        case .transport(let detail): return "网络请求失败：\(detail)"
        case .decoding(let detail): return "响应解析失败：\(detail)"
        }
    }

    /// 限流、过载与 5xx 都按退避重试；鉴权、请求体、解码错误重试没有意义。
    var isRetryable: Bool {
        switch self {
        case .rateLimited, .overloaded, .server: return true
        default: return false
        }
    }
}
