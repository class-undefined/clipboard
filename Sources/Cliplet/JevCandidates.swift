import AppKit
import ImageIO

/// 一条送去判断的候选。`id` 是问题选项名，`clipID` 才是本地条目。
struct JevCandidate: Equatable {
    let id: String
    let clipID: UUID
    let kind: ClipKind
    let title: String
    let source: String
    let ageSeconds: Int
    let fingerprint: String
    let stateValue: JevValue

    /// 选项说明：让模型知道 c1/c2 分别指哪一条，内容本身在 state 里。
    var optionLabel: String {
        "候选 \(id)：来自\(source)的\(kind.label)，\(ageSeconds) 秒前复制"
    }
}

enum JevRequestBuilder {
    static let candidateLimitRange = 3...12
    static let defaultCandidateLimit = 8
    /// 单条候选送出的文本上限。Jev 的 state 预算是 32k token，这个值远低于上限。
    static let maxTextCharacters = 400
    static let maxNearbyCharacters = 600

    /// 目标应用上下文。窗口标题与焦点信息只在用户开启并授予辅助功能权限时才有值。
    struct Context: Equatable {
        var appName: String
        var bundleID: String?
        var windowTitle: String?
        var focusedRole: String?
        var nearbyText: String?

        var fingerprint: String {
            [appName, bundleID ?? "", windowTitle ?? "", focusedRole ?? "", nearbyText ?? ""]
                .joined(separator: "\u{1}")
        }
    }

    // MARK: - 候选构造

    /// 传入的必须是完整条目（`ClipboardStore.fullClip` 的结果），
    /// 图片尺寸与文件列表都只在完整 payload 里。
    static func candidates(from clips: [Clip], now: Date = Date(), limit: Int = defaultCandidateLimit,
                           excludedBundleIDs: Set<String> = []) -> [JevCandidate] {
        let bounded = min(max(limit, candidateLimitRange.lowerBound), candidateLimitRange.upperBound)
        var result: [JevCandidate] = []
        for clip in clips {
            guard result.count < bounded else { break }
            if let bundle = clip.bundleID, excludedBundleIDs.contains(bundle) { continue }
            let id = "c\(result.count + 1)"
            result.append(JevCandidate(id: id, clipID: clip.id, kind: clip.kind,
                                       title: clip.title, source: clip.source,
                                       ageSeconds: max(0, Int(now.timeIntervalSince(clip.createdAt))),
                                       fingerprint: clip.fingerprint,
                                       stateValue: stateValue(clip, id: id, now: now)))
        }
        return result
    }

    private static func stateValue(_ clip: Clip, id: String, now: Date) -> JevValue {
        var fields: [String: JevValue] = [
            "id": .text(id),
            "kind": .text(clip.kind.rawValue),
            "source_app": .text(clip.source),
            "age_seconds": .int(max(0, Int(now.timeIntervalSince(clip.createdAt))))
        ]
        switch clip.kind {
        case .text, .code, .color:
            fields["text"] = .text(truncate(clip.text, maxTextCharacters))
        case .link:
            fields["url"] = .text(truncate(clip.text, maxTextCharacters))
        case .image:
            // Jev 只接受文本，没有 OCR 时图片内容不可读，只能给出可核实的元信息。
            var image: [String: JevValue] = [
                "content_readable": .bool(false),
                "note": .text("图片像素内容未做 OCR，无法读取；只能依据来源、尺寸与时间推断")
            ]
            if let size = pixelSize(clip) {
                image["pixel_size"] = .text("\(size.width)x\(size.height)")
                image["aspect_ratio"] = .number((Double(size.width) / Double(max(size.height, 1)) * 100).rounded() / 100)
            }
            if let name = fileNames(clip).first { image["file_name"] = .text(name) }
            fields["image"] = .object(image)
        case .file:
            let names = fileNames(clip)
            fields["file_count"] = .int(max(names.count, clip.fileCount))
            fields["files"] = .array(names.prefix(5).map { name in
                .object(["name": .text(name), "ext": .text(URL(fileURLWithPath: name).pathExtension)])
            })
            if let directory = clip.fileURLs.first?.deletingLastPathComponent().lastPathComponent {
                fields["directory"] = .text(directory)
            }
        }
        return .object(fields)
    }

    private static func truncate(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }

    private static func fileNames(_ clip: Clip) -> [String] {
        clip.fileURLs.map(\.lastPathComponent)
    }

    /// 取原始像素尺寸，不用缩略图尺寸（缩略图最长边被压到 480）。
    static func pixelSize(_ clip: Clip) -> (width: Int, height: Int)? {
        let wanted: Set<String> = [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue]
        for rep in clip.payload.flatMap({ $0 }) where wanted.contains(rep.type) {
            guard let source = CGImageSourceCreateWithData(rep.data as CFData,
                                                           [kCGImageSourceShouldCache: false] as CFDictionary),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else { continue }
            return (width, height)
        }
        return nil
    }

    // MARK: - state 与 questions

    static func state(context: Context, candidates: [JevCandidate]) -> JevValue {
        var app: [String: JevValue] = ["name": .text(context.appName)]
        if let bundleID = context.bundleID { app["bundle_id"] = .text(bundleID) }
        if let windowTitle = context.windowTitle, !windowTitle.isEmpty {
            app["window_title"] = .text(truncate(windowTitle, maxTextCharacters))
        }
        if let role = context.focusedRole { app["focused_role"] = .text(role) }
        if let nearby = context.nearbyText, !nearby.isEmpty {
            app["nearby_text"] = .text(truncate(nearby, maxNearbyCharacters))
        }
        return .object([
            "target_app": .object(app),
            "candidates": .array(candidates.map(\.stateValue))
        ])
    }

    static func questions(candidates: [JevCandidate]) -> [String: JevQuestion] {
        var questions: [String: JevQuestion] = [:]
        var criteria: [String: String?] = [:]
        for candidate in candidates {
            criteria[candidate.id] = candidate.optionLabel
        }
        criteria[Self.uncertainOption] = "没有任何候选与当前场景匹配，或候选之间无法区分"
        questions[Self.pickQuestion] = .choice(
            instructions: .text("""
            用户即将把剪切板内容粘贴到 target_app 指向的应用中。请从 candidates 里选出最符合当前场景的一条：\
            它应当与目标应用的用途、窗口标题、焦点输入框的角色、光标附近的文本相衔接，并考虑复制的时间先后。
            只在确实存在合理匹配时才选择候选；没有明显匹配或无法区分时选择 \(Self.uncertainOption)。
            """),
            criteria: criteria)

        for candidate in candidates {
            questions[sensitivityQuestion(candidate.id)] = .choice(
                instructions: .text("""
                candidates 中 id 为 \(candidate.id) 的这一条内容，如果被粘贴到 target_app 中，\
                是否包含不应直接显示给他人的内容？请只判断这一条。
                """),
                criteria: [
                    "public": "公开或无害内容：公开链接、通用代码、示例文本、不含个人信息的说明",
                    "personal": "个人隐私但不是凭据：私人消息、姓名、住址、日程、内部讨论",
                    "credential": "凭据类：密码、API Key、访问令牌、私钥、身份证号、银行卡号",
                    "financial": "财务与商务敏感：报价、账单、合同金额、薪资、未公开的经营数据"
                ])
        }
        return questions
    }

    static let pickQuestion = "pick"
    static let uncertainOption = "uncertain"
    static func sensitivityQuestion(_ candidateID: String) -> String { "sensitivity_\(candidateID)" }

    static func request(context: Context, candidates: [JevCandidate], model: String) -> JevRequest {
        JevRequest(state: state(context: context, candidates: candidates),
                   model: model,
                   questions: questions(candidates: candidates))
    }

    /// 候选与上下文都没变时复用上一次结果，避免重复计费。
    static func fingerprint(context: Context, candidates: [JevCandidate]) -> String {
        ([context.fingerprint] + candidates.map { "\($0.clipID.uuidString):\($0.fingerprint)" })
            .joined(separator: "\u{1}")
    }
}
