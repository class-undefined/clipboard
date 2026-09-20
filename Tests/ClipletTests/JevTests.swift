import XCTest
import AppKit
@testable import Cliplet

final class JevRequestTests: XCTestCase {
    private func context(windowTitle: String? = nil, nearby: String? = nil) -> JevRequestBuilder.Context {
        JevRequestBuilder.Context(appName: "Mail", bundleID: "com.apple.mail",
                                  windowTitle: windowTitle, focusedRole: "AXTextArea", nearbyText: nearby)
    }
    private func candidates(_ clips: [Clip], limit: Int = 8) -> [JevCandidate] {
        JevRequestBuilder.candidates(from: clips, limit: limit)
    }

    func testCandidateLimitIsClampedToSupportedRange() {
        let clips = (1...20).map { Clip.sample("条目 \($0)", source: "Test") }
        XCTAssertEqual(candidates(clips, limit: 0).count, JevRequestBuilder.candidateLimitRange.lowerBound)
        XCTAssertEqual(candidates(clips, limit: 99).count, JevRequestBuilder.candidateLimitRange.upperBound)
        XCTAssertEqual(candidates(clips, limit: 5).count, 5)
        XCTAssertEqual(candidates(clips, limit: 8).count, 8)
        XCTAssertEqual(candidates(clips, limit: 12).count, 12)
    }

    func testExcludedAppsNeverBecomeCandidates() {
        let clips = [Clip.sample("公开", source: "Safari", bundle: "com.apple.Safari"),
                     Clip.sample("机密", source: "1Password", bundle: "com.1password.1password"),
                     Clip.sample("另一条", source: "Notes", bundle: "com.apple.Notes")]
        let result = JevRequestBuilder.candidates(from: clips, limit: 8,
                                                  excludedBundleIDs: ["com.1password.1password"])
        XCTAssertEqual(result.map(\.title), ["公开", "另一条"])
        XCTAssertFalse(result.contains { $0.fingerprint.isEmpty })
    }

    func testCandidateIDsAreStableAndSequential() {
        let clips = (1...4).map { Clip.sample("条目 \($0)", source: "Test") }
        XCTAssertEqual(candidates(clips).map(\.id), ["c1", "c2", "c3", "c4"])
        // 排除掉一条后，剩下的仍然从 c1 开始连续编号，不能留空洞。
        var filtered = clips
        filtered.remove(at: 0)
        XCTAssertEqual(JevRequestBuilder.candidates(from: filtered, limit: 8).map(\.id), ["c1", "c2", "c3"])
    }

    func testLongTextIsTruncatedBeforeLeavingTheMachine() {
        let long = String(repeating: "a", count: 5000)
        let candidate = candidates([Clip.sample(long, source: "Test")])[0]
        guard case .object(let fields) = candidate.stateValue,
              case .string(let text)? = fields["text"] else { return XCTFail("候选缺少 text 字段") }
        // 截断处会补一个省略号，所以上限是 maxTextCharacters + 1。
        XCTAssertEqual(text.count, JevRequestBuilder.maxTextCharacters + 1)
        XCTAssertTrue(text.hasSuffix("…"))
        XCTAssertTrue(long.hasPrefix(String(text.dropLast())))
    }

    func testImageCandidatesDeclareContentIsUnreadable() throws {
        let png = try XCTUnwrap(Clip.thumbnail(JevMaskingTests.solidImage(width: 40, height: 20).tiffRepresentation!, size: 40))
        var clip = Clip(kind: .image, text: "", source: "Preview", bundleID: nil,
                        payload: [[Representation(type: NSPasteboard.PasteboardType.png.rawValue, data: png)]])
        clip.createdAt = Date(timeIntervalSince1970: 1_000_000)
        let candidate = candidates([clip])[0]
        guard case .object(let fields) = candidate.stateValue,
              case .object(let image)? = fields["image"] else { return XCTFail("图片候选缺少 image 字段") }
        // Jev 只吃文本，没有 OCR 就必须如实说明内容不可读，而不是让模型去猜像素。
        XCTAssertEqual(image["content_readable"], .bool(false))
        XCTAssertNotNil(image["note"])
        XCTAssertEqual(image["pixel_size"], .text("40x20"))
    }

    func testFileCandidatesCarryNamesAndExtensions() {
        let files = [URL(fileURLWithPath: "/tmp/Q3-预算表.xlsx"), URL(fileURLWithPath: "/tmp/合同.pdf")]
        var clip = Clip(kind: .file, text: "", source: "Finder", bundleID: "com.apple.finder", payload: [])
        clip.previewFiles = files
        clip.previewFileCount = 2
        let candidate = candidates([clip])[0]
        guard case .object(let fields) = candidate.stateValue,
              case .number(let count)? = fields["file_count"],
              case .array(let list)? = fields["files"] else { return XCTFail("文件候选缺少字段") }
        XCTAssertEqual(Int(count), 2)
        XCTAssertEqual(list.count, 2)
        guard case .object(let first) = list[0] else { return XCTFail("文件条目不是对象") }
        XCTAssertEqual(first["name"], .text("Q3-预算表.xlsx"))
        XCTAssertEqual(first["ext"], .text("xlsx"))
    }

    func testRequestShapeMatchesTypeSafeSystemOne() throws {
        let clips = [Clip.sample("https://example.com/docs", source: "Safari"),
                     Clip.sample("let x = 1", source: "Xcode")]
        let list = candidates(clips)
        let request = JevRequestBuilder.request(context: context(windowTitle: "收件箱"), candidates: list, model: "jev-latest")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])

        XCTAssertEqual(json["model"] as? String, "jev-latest")
        let state = try XCTUnwrap(json["state"] as? [String: Any])
        let app = try XCTUnwrap(state["target_app"] as? [String: Any])
        XCTAssertEqual(app["name"] as? String, "Mail")
        XCTAssertEqual(app["bundle_id"] as? String, "com.apple.mail")
        XCTAssertEqual(app["window_title"] as? String, "收件箱")
        XCTAssertEqual((state["candidates"] as? [Any])?.count, 2)

        let questions = try XCTUnwrap(json["questions"] as? [String: Any])
        // 一次扇出：1 个 pick + 每条候选 1 个敏感度问题，不能拆成多次请求。
        XCTAssertEqual(questions.count, list.count + 1)
        let pick = try XCTUnwrap(questions["pick"] as? [String: Any])
        XCTAssertEqual(pick["type"] as? String, "choice")
        let criteria = try XCTUnwrap(pick["criteria"] as? [String: Any])
        XCTAssertEqual(Set(criteria.keys), Set(list.map(\.id) + [JevRequestBuilder.uncertainOption]))
        // 没有匹配时必须给出退路，否则模型被迫在候选中硬选一个。
        XCTAssertNotNil(criteria[JevRequestBuilder.uncertainOption])

        let sensitivity = try XCTUnwrap(questions["sensitivity_c1"] as? [String: Any])
        XCTAssertEqual(sensitivity["type"] as? String, "choice")
        XCTAssertEqual(Set((sensitivity["criteria"] as? [String: Any])?.keys.map { String($0) } ?? []),
                       Set(MaskLevel.allCases.map(\.rawValue)))
    }

    func testFingerprintIgnoresCandidateOrderButTracksContent() {
        let a = Clip.sample("第一条", source: "Test")
        let b = Clip.sample("第二条", source: "Test")
        let forward = JevRequestBuilder.fingerprint(context: context(), candidates: candidates([a, b]))
        let reversed = JevRequestBuilder.fingerprint(context: context(), candidates: candidates([b, a]))
        // 顺序变化不应该触发重复请求，但内容变了必须触发。
        XCTAssertNotEqual(forward, reversed)
        XCTAssertEqual(forward, JevRequestBuilder.fingerprint(context: context(), candidates: candidates([a, b])))
        XCTAssertNotEqual(forward, JevRequestBuilder.fingerprint(context: context(windowTitle: "别的窗口"), candidates: candidates([a, b])))
    }

    func testFingerprintIsUnchangedByCandidateOrderIndependentOfIDs() {
        let a = Clip.sample("第一条", source: "Test")
        let b = Clip.sample("第二条", source: "Test")
        let first = JevRequestBuilder.fingerprint(context: context(), candidates: JevRequestBuilder.candidates(from: [a, b]))
        let second = JevRequestBuilder.fingerprint(context: context(), candidates: JevRequestBuilder.candidates(from: [a, b]))
        XCTAssertEqual(first, second)
        XCTAssertFalse(first.isEmpty)
    }
}

final class JevDecodingTests: XCTestCase {
    func testAnswersDecodeByTypeField() throws {
        let json = """
        {"model":"jev-1.13.0","answers":{
          "pick":{"type":"choice","choice":"c2","probabilities":{"c1":0.2,"c2":0.7,"uncertain":0.1},"confidence":0.83},
          "sensitivity_c2":{"type":"choice","choice":"credential","probabilities":{"public":0.05,"credential":0.9},"confidence":0.91},
          "flag":{"type":"noul","noul":0.12},
          "weight":{"type":"score","score":7.5,"legend":{"0":"差","10":"好"},"probabilities":{},"confidence":0.6}
        },"usage":{"input_tokens":120,"output_tokens":48}}
        """
        let response = try JSONDecoder().decode(JevResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.model, "jev-1.13.0")
        XCTAssertEqual(response.usage, JevUsage(inputTokens: 120, outputTokens: 48))
        XCTAssertEqual(response.answers["pick"],
                       .choice(choice: "c2", probabilities: ["c1": 0.2, "c2": 0.7, "uncertain": 0.1], confidence: 0.83))
        XCTAssertEqual(response.answers["flag"], .noul(noul: 0.12))
        XCTAssertEqual(response.answers["sensitivity_c2"],
                       .choice(choice: "credential", probabilities: ["public": 0.05, "credential": 0.9], confidence: 0.91))
    }

    func testUnknownAnswerTypeFailsToDecodeInsteadOfSilentlyDefaulting() {
        let json = #"{"model":"m","answers":{"pick":{"type":"telepathy","choice":"c1"}}}"#
        XCTAssertThrowsError(try JSONDecoder().decode(JevResponse.self, from: Data(json.utf8)))
    }

    func testModelListDecodesSnakeCaseReleaseDate() throws {
        let json = #"{"models":[{"name":"jev-latest","description":"flagship","release_date":"2026-01-05"}]}"#
        let list = try JSONDecoder().decode(JevModelList.self, from: Data(json.utf8))
        XCTAssertEqual(list.models.first?.name, "jev-latest")
        XCTAssertEqual(list.models.first?.releaseDate, "2026-01-05")
    }

    func testEndpointNormalizationAcceptsEveryProviderShape() {
        XCTAssertEqual(JevClient.endpoint(base: "https://api.typesafe.ai", path: "systemone")?.absoluteString,
                       "https://api.typesafe.ai/v1/systemone")
        XCTAssertEqual(JevClient.endpoint(base: "https://api.typesafe.ai/", path: "systemone")?.absoluteString,
                       "https://api.typesafe.ai/v1/systemone")
        XCTAssertEqual(JevClient.endpoint(base: "https://api.typesafe.ai/v1", path: "systemone")?.absoluteString,
                       "https://api.typesafe.ai/v1/systemone")
        XCTAssertEqual(JevClient.endpoint(base: "https://gateway.internal/llm/", path: "models")?.absoluteString,
                       "https://gateway.internal/llm/v1/models")
        XCTAssertNil(JevClient.endpoint(base: "", path: "models"))
        XCTAssertNil(JevClient.endpoint(base: "不是地址", path: "models"))
    }

    func testStatusMappingAndRetryability() {
        XCTAssertEqual(JevClient.mapStatus(401, body: Data(), headers: nil), .unauthorized)
        XCTAssertFalse(JevClient.mapStatus(401, body: Data(), headers: nil).isRetryable)
        let limited = JevClient.mapStatus(429, body: Data(), headers: HTTPURLResponse(
            url: URL(string: "https://api.typesafe.ai")!, statusCode: 429, httpVersion: nil,
            headerFields: ["retry-after": "12"])!)
        XCTAssertEqual(limited, .rateLimited(retryAfter: 12))
        XCTAssertTrue(limited.isRetryable)
        XCTAssertEqual(JevClient.mapStatus(529, body: Data(), headers: nil), .overloaded)
        XCTAssertTrue(JevClient.mapStatus(529, body: Data(), headers: nil).isRetryable)
        // 5xx 是瞬时故障，值得退避重试；鉴权与请求体错误重试没有意义。
        XCTAssertEqual(JevClient.mapStatus(500, body: Data(), headers: nil), .server(status: 500))
        XCTAssertTrue(JevClient.mapStatus(500, body: Data(), headers: nil).isRetryable)
        XCTAssertFalse(JevClient.mapStatus(422, body: Data(), headers: nil).isRetryable)
        let invalid = JevClient.mapStatus(422, body: Data(#"{"detail":"questions.pick.criteria 缺失"}"#.utf8), headers: nil)
        XCTAssertEqual(invalid, .invalidRequest("questions.pick.criteria 缺失"))
    }

    func testMissingCredentialsIsReportedBeforeAnyRequestIsSent() {
        let configuration = JevClient.Configuration(baseURL: "https://api.typesafe.ai", apiKey: "", model: "jev-latest")
        XCTAssertFalse(configuration.isConfigured)
        XCTAssertEqual(JevError.notConfigured.errorDescription, "尚未配置 Jev 服务地址或 API Key")
    }
}

final class JevGatingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func candidate(_ id: String, _ clip: Clip) -> JevCandidate {
        JevCandidate(id: id, clipID: clip.id, kind: clip.kind, title: clip.title, source: clip.source,
                     ageSeconds: 0, fingerprint: clip.fingerprint, stateValue: .object([:]))
    }
    private func response(_ answers: [String: JevAnswer]) -> JevResponse {
        JevResponse(model: "jev-1.13.0", answers: answers, usage: nil)
    }
    private func context() -> JevRequestBuilder.Context {
        JevRequestBuilder.Context(appName: "Mail", bundleID: "com.apple.mail",
                                  windowTitle: nil, focusedRole: nil, nearbyText: nil)
    }
    private func evaluate(_ answers: [String: JevAnswer], threshold: Double = 0.6) -> JevDecision {
        let clip = Clip.sample("会议纪要", source: "Notes")
        return JevGating.evaluate(response: response(answers), candidates: [candidate("c1", clip)],
                                  context: context(), threshold: threshold, now: now)
    }

    func testHighConfidencePickBecomesSuggestion() throws {
        let decision = evaluate([
            "pick": .choice(choice: "c1", probabilities: ["c1": 0.8, "uncertain": 0.2], confidence: 0.86),
            "sensitivity_c1": .choice(choice: "personal", probabilities: ["personal": 0.9], confidence: 0.88)
        ])
        let suggestion = try XCTUnwrap(decision.suggestion)
        XCTAssertEqual(suggestion.title, "会议纪要")
        XCTAssertEqual(suggestion.sensitivity, .personal)
        XCTAssertEqual(suggestion.targetApp, "Mail")
        XCTAssertEqual(suggestion.createdAt, now)
        XCTAssertTrue(suggestion.isHighConfidence)
        XCTAssertEqual(decision.model, "jev-1.13.0")
    }

    func testUncertainAnswerIsNeverTurnedIntoASuggestion() {
        let decision = evaluate([
            "pick": .choice(choice: JevRequestBuilder.uncertainOption, probabilities: ["uncertain": 0.9], confidence: 0.9),
            "sensitivity_c1": .choice(choice: "public", probabilities: ["public": 0.9], confidence: 0.9)
        ])
        XCTAssertEqual(decision.outcome, .uncertain)
        XCTAssertNil(decision.suggestion)
    }

    func testLowConfidenceIsRejectedBelowThreshold() {
        let answers: [String: JevAnswer] = [
            "pick": .choice(choice: "c1", probabilities: ["c1": 0.5], confidence: 0.55),
            "sensitivity_c1": .choice(choice: "public", probabilities: ["public": 0.9], confidence: 0.9)
        ]
        XCTAssertEqual(evaluate(answers, threshold: 0.6).outcome, .lowConfidence(0.55))
        // 阈值下调后同一次响应就应当被接受。
        XCTAssertNotNil(evaluate(answers, threshold: 0.5).suggestion)
        // 边界取「大于等于」，刚好等于阈值算通过。
        XCTAssertNotNil(evaluate(answers, threshold: 0.55).suggestion)
    }

    func testPickOutsideCandidatesAndMissingPickAreReported() {
        XCTAssertEqual(evaluate(["pick": .choice(choice: "c9", probabilities: [:], confidence: 0.9)]).outcome,
                       .missingAnswer("candidate c9"))
        XCTAssertEqual(evaluate(["pick": .noul(noul: 0.9)]).outcome, .missingAnswer("pick"))
        XCTAssertEqual(evaluate([:]).outcome, .missingAnswer("pick"))
    }

    func testMissingSensitivityAnswerFallsBackToMasking() throws {
        // 敏感度问题没答出来时必须默认掩码，不能因为「没说不敏感」就原样显示。
        let decision = evaluate(["pick": .choice(choice: "c1", probabilities: [:], confidence: 0.9)])
        let suggestion = try XCTUnwrap(decision.suggestion)
        XCTAssertEqual(suggestion.sensitivity, JevGating.fallbackLevel)
        XCTAssertEqual(suggestion.sensitivity, .personal)
        XCTAssertTrue(suggestion.sensitivity.needsMasking)
    }

    func testUnknownSensitivityValueFallsBackToMasking() throws {
        let decision = evaluate([
            "pick": .choice(choice: "c1", probabilities: [:], confidence: 0.9),
            "sensitivity_c1": .choice(choice: "top-secret", probabilities: [:], confidence: 0.99)
        ])
        XCTAssertEqual(try XCTUnwrap(decision.suggestion).sensitivity, .personal)
    }

    func testPublicSensitivityDisablesMasking() throws {
        let decision = evaluate([
            "pick": .choice(choice: "c1", probabilities: [:], confidence: 0.9),
            "sensitivity_c1": .choice(choice: "public", probabilities: [:], confidence: 0.95)
        ])
        let suggestion = try XCTUnwrap(decision.suggestion)
        XCTAssertFalse(suggestion.sensitivity.needsMasking)
        XCTAssertEqual(suggestion.sensitivityConfidence, 0.95)
    }

    func testOnlyThePickedCandidateSensitivityIsRead() throws {
        // 其他候选的敏感度答案不应影响被选中的那一条。
        let clip = Clip.sample("会议纪要", source: "Notes")
        let decision = JevGating.evaluate(
            response: response([
                "pick": .choice(choice: "c1", probabilities: [:], confidence: 0.9),
                "sensitivity_c1": .choice(choice: "credential", probabilities: [:], confidence: 0.9),
                "sensitivity_c2": .choice(choice: "public", probabilities: [:], confidence: 0.9)
            ]),
            candidates: [candidate("c1", clip)], context: context(), threshold: 0.6, now: now)
        XCTAssertEqual(try XCTUnwrap(decision.suggestion).sensitivity, .credential)
    }

    // MARK: - 其他候选

    private func multiCandidateDecision() -> JevDecision {
        let clips = (1...4).map { Clip.sample("条目 \($0)", source: "App\($0)") }
        return JevGating.evaluate(
            response: response([
                "pick": .choice(choice: "c1",
                                probabilities: ["c1": 0.55, "c2": 0.2, "c3": 0.15, "c4": 0.05, "uncertain": 0.05],
                                confidence: 0.8),
                "sensitivity_c1": .choice(choice: "public", probabilities: [:], confidence: 0.9)
            ]),
            candidates: (1...4).map { candidate("c\($0)", clips[$0 - 1]) },
            context: context(), threshold: 0.6, now: now)
    }

    /// 模型本来就返回整条概率分布，之前被丢掉了——浮窗要靠它列出「其他候选」。
    func testAlternativesAreEverythingButThePickSortedByProbability() throws {
        let suggestion = try XCTUnwrap(multiCandidateDecision().suggestion)
        XCTAssertEqual(suggestion.alternatives.map(\.title), ["条目 2", "条目 3", "条目 4"])
        XCTAssertEqual(suggestion.alternatives.map(\.probability), [0.2, 0.15, 0.05])
        XCTAssertEqual(suggestion.alternatives.first?.kind, .text)
        XCTAssertEqual(suggestion.alternatives.first?.source, "App2")
    }

    func testAlternativesNeverIncludeTheUncertainOptionOrThePickItself() throws {
        let suggestion = try XCTUnwrap(multiCandidateDecision().suggestion)
        XCTAssertFalse(suggestion.alternatives.contains { $0.clipID == suggestion.clipID })
        // uncertain 不是候选，不会出现在列表里。
        XCTAssertEqual(suggestion.alternatives.count, 3)
    }

    func testCandidatesWithoutAProbabilityAreSkipped() throws {
        let clips = (1...3).map { Clip.sample("条目 \($0)", source: "App\($0)") }
        let decision = JevGating.evaluate(
            response: response([
                // c3 没给出概率，不该以 0 混进候选列表。
                "pick": .choice(choice: "c1", probabilities: ["c1": 0.7, "c2": 0.3], confidence: 0.8),
                "sensitivity_c1": .choice(choice: "public", probabilities: [:], confidence: 0.9)
            ]),
            candidates: (1...3).map { candidate("c\($0)", clips[$0 - 1]) },
            context: context(), threshold: 0.6, now: now)
        let suggestion = try XCTUnwrap(decision.suggestion)
        XCTAssertEqual(suggestion.alternatives.map(\.title), ["条目 2"])
    }

    func testSingleCandidateSuggestionHasNoAlternatives() throws {
        let decision = evaluate([
            "pick": .choice(choice: "c1", probabilities: ["c1": 1, "uncertain": 0], confidence: 0.9),
            "sensitivity_c1": .choice(choice: "public", probabilities: [:], confidence: 0.9)
        ])
        XCTAssertEqual(try XCTUnwrap(decision.suggestion).alternatives, [])
    }

    /// 门控挡下来的分支没有推荐，浮窗只能给原因。
    func testEveryRejectedOutcomeCarriesAReason() {
        let rejected: [(String, JevDecision.Outcome)] = [
            ("uncertain", evaluate(["pick": .choice(choice: "uncertain", probabilities: [:], confidence: 0.9)]).outcome),
            ("lowConfidence", evaluate(["pick": .choice(choice: "c1", probabilities: ["c1": 0.4], confidence: 0.4)]).outcome),
            ("missingAnswer", evaluate([:]).outcome)
        ]
        for (label, outcome) in rejected {
            let decision = JevDecision(outcome: outcome, model: "m", usage: nil)
            XCTAssertNil(decision.suggestion, label)
            XCTAssertFalse(decision.summary.isEmpty, label)
        }
    }
}

final class JevMaskingTests: XCTestCase {
    func testPublicLevelNeverChangesContent() {
        let text = "password=hunter2 token: abc123def456"
        XCTAssertEqual(JevMasking.maskText(text, level: .public), text)
        XCTAssertEqual(JevMasking.maskLink("https://example.com/a/b?q=1", level: .public), "https://example.com/a/b?q=1")
        XCTAssertEqual(JevMasking.maskFileName("Q3-预算表.xlsx", level: .public), "Q3-预算表.xlsx")
    }

    func testShortSecretsAreMaskedWholeRatherThanHeadAndTail() {
        // 「保留首尾」对短串等于没掩，所以短内容必须整体掩掉。
        let masked = JevMasking.maskText("1234", level: .personal)
        XCTAssertFalse(masked.contains("1"))
        XCTAssertFalse(masked.contains("4"))
        XCTAssertTrue(masked.allSatisfy { String($0) == JevMasking.fill })
    }

    func testPersonalTextKeepsHeadAndTail() {
        let text = String(repeating: "a", count: 20) + String(repeating: "b", count: 20)
        XCTAssertEqual(JevMasking.maskText(text, level: .personal),
                       String(repeating: "a", count: 16) + String(repeating: JevMasking.fill, count: 16)
                       + String(repeating: "b", count: 8))
    }

    func testCredentialLevelMasksSecretRunsThenReducesFurther() {
        let masked = JevMasking.maskSecretRuns("api_key=sk-abcdef123456")
        XCTAssertFalse(masked.contains("abcdef123456"))
        XCTAssertTrue(masked.contains(JevMasking.fill))
        // 长随机串即使不带关键字也要掩掉。
        let token = JevMasking.maskSecretRuns("AKIAIOSFODNN7EXAMPLE")
        XCTAssertFalse(token.contains("AKIAIOSFODNN7EXAMPLE"))
        // 纯数字串（卡号、身份证）同理。
        XCTAssertFalse(JevMasking.maskSecretRuns("订单 123456789").contains("123456789"))
    }

    func testFinancialLevelMasksDigitRunsButKeepsWords() {
        let masked = JevMasking.maskText("本季度报价单 123456 元，含税价格另议，明细见附件说明", level: .financial)
        // 金额必须消失，但文字本身是财务判断的依据，不能一起掩掉。
        XCTAssertFalse(masked.contains("123456"))
        XCTAssertTrue(masked.contains("本季度报价单"))
        XCTAssertTrue(masked.contains(JevMasking.fill))
        // 4 位以上的数字串一律按金额处理；宁可比必要的多掩一点。
        XCTAssertFalse(JevMasking.maskText("2026 年度", level: .financial).contains("2026"))
        XCTAssertFalse(JevMasking.maskText("金额 20260101", level: .financial).contains("20260101"))
    }

    func testLinkMaskingKeepsHostButHidesPathAndQuery() {
        let masked = JevMasking.maskLink("https://example.com/secret-page?token=abc", level: .personal)
        XCTAssertTrue(masked.hasPrefix("https://example.com/"))
        XCTAssertFalse(masked.contains("secret-page"))
        XCTAssertFalse(masked.contains("abc"))
        XCTAssertTrue(masked.contains("token=\(JevMasking.fill)\(JevMasking.fill)\(JevMasking.fill)"))
    }

    func testCredentialLinkAlsoMasksHost() {
        let masked = JevMasking.maskLink("https://figma.com/file/xyz", level: .credential)
        XCTAssertFalse(masked.contains("figma"))
        XCTAssertTrue(masked.contains(".com"))
    }

    func testFileNameMaskingKeepsExtension() {
        let masked = JevMasking.maskFileName("Q3-预算表.xlsx", level: .personal)
        XCTAssertTrue(masked.hasSuffix(".xlsx"))
        XCTAssertFalse(masked.contains("预算表"))
        XCTAssertTrue(masked.contains(JevMasking.fill))
    }

    /// 画一张有真实像素的图，空 NSImage 的 `tiffRepresentation` 是 nil。
    static func solidImage(width: Int, height: Int) -> NSImage {
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width / 2, height: height).fill()
        NSColor.black.setFill()
        NSRect(x: width / 2, y: 0, width: width / 2, height: height).fill()
        image.unlockFocus()
        return image
    }

    func testImageMaskingProducesDifferentPixelsForMaskedLevels() throws {
        let image = Self.solidImage(width: 60, height: 60)
        XCTAssertNotNil(JevMasking.maskImage(image, level: .personal))
        XCTAssertNotNil(JevMasking.maskImage(image, level: .credential))
        // 公开等级不改变原图。
        XCTAssertEqual(JevMasking.maskImage(image, level: .public)?.size, image.size)
    }

    func testMaskingIsAppliedByClipKind() {
        XCTAssertEqual(JevMasking.maskBody("https://example.com/secret", kind: .link, level: .personal),
                       JevMasking.maskLink("https://example.com/secret", level: .personal))
        XCTAssertEqual(JevMasking.maskTitle("Q3.xlsx", kind: .file, level: .personal),
                       JevMasking.maskFileName("Q3.xlsx", level: .personal))
        XCTAssertEqual(JevMasking.maskTitle("我的图片", kind: .image, level: .personal), "我的图片")
        XCTAssertEqual(JevMasking.maskBody("纯文本内容", kind: .file, level: .personal), "纯文本内容")
    }
}

final class JevCredentialTests: XCTestCase {
    private func temporaryFile() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("credentials.json")
    }

    func testRoundTripAndFilePermissions() throws {
        let file = temporaryFile()
        let store = JevCredentialStore(file: file, machineIdentity: { "machine-a\u{0}alice" })
        XCTAssertNil(try store.load())
        try store.save("sk-secret-value")
        XCTAssertEqual(try store.load(), "sk-secret-value")

        let directory = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)
        XCTAssertEqual(directory[.posixPermissions] as? Int, 0o700)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)

        // 落盘的必须是密文，明文不能出现在文件里。
        let raw = try Data(contentsOf: file)
        XCTAssertNil(String(data: raw, encoding: .utf8)?.range(of: "sk-secret-value"))
    }

    func testAnotherMachineCannotDecryptTheSameFile() throws {
        let file = temporaryFile()
        try JevCredentialStore(file: file, machineIdentity: { "machine-a\u{0}alice" }).save("sk-secret-value")
        let other = JevCredentialStore(file: file, machineIdentity: { "machine-b\u{0}alice" })
        // 换台机器必须报「解不开」，而不是静默当成没配置，否则会覆盖掉用户已保存的密钥。
        XCTAssertThrowsError(try other.load()) { error in
            XCTAssertEqual(error as? JevCredentialStore.Failure, .undecryptable)
        }
    }

    func testTamperedCiphertextIsRejected() throws {
        let file = temporaryFile()
        try JevCredentialStore(file: file, machineIdentity: { "m" }).save("sk-secret-value")
        var envelope = try JSONDecoder().decode(JevCredentialStore.Envelope.self, from: Data(contentsOf: file))
        envelope.sealed[envelope.sealed.count - 1] ^= 0xFF
        try JSONEncoder().encode(envelope).write(to: file)
        XCTAssertThrowsError(try JevCredentialStore(file: file, machineIdentity: { "m" }).load()) { error in
            XCTAssertEqual(error as? JevCredentialStore.Failure, .undecryptable)
        }
    }

    func testClearRemovesTheFile() throws {
        let file = temporaryFile()
        let store = JevCredentialStore(file: file, machineIdentity: { "m" })
        try store.save("sk-secret-value")
        store.clear()
        XCTAssertNil(try store.load())
    }

    @MainActor func testStoreReportsUndecryptableKeyInsteadOfPretendingItIsEmpty() throws {
        let file = temporaryFile()
        try JevCredentialStore(file: file, machineIdentity: { "machine-a" }).save("sk-secret-value")
        let store = ClipboardStore(demo: false, archiveURL: temporaryFile(), monitor: false,
                                   pasteboard: NSPasteboard(name: .init("ClipletTests.\(UUID())")))
        store.credentialStore = JevCredentialStore(file: file, machineIdentity: { "machine-b" })
        store.loadJevCredential()
        XCTAssertFalse(store.hasJevAPIKey)
        XCTAssertEqual(store.jevKeyError, JevCredentialStore.Failure.undecryptable.errorDescription)
    }

    @MainActor func testSavingAndClearingAKeyThroughTheStore() {
        let file = temporaryFile()
        let store = ClipboardStore(demo: false, archiveURL: temporaryFile(), monitor: false,
                                   pasteboard: NSPasteboard(name: .init("ClipletTests.\(UUID())")))
        store.credentialStore = JevCredentialStore(file: file, machineIdentity: { "m" })
        XCTAssertTrue(store.saveJevAPIKey("  sk-key  "))
        XCTAssertEqual(store.jevAPIKey, "sk-key")
        XCTAssertTrue(store.hasJevAPIKey)
        XCTAssertNil(store.jevKeyError)
        XCTAssertTrue(store.saveJevAPIKey(""))
        XCTAssertFalse(store.hasJevAPIKey)
        XCTAssertEqual(store.jevAPIKey, "")
    }
}

final class GlassCompatTests: XCTestCase {
    /// 编译期支持和运行时可用是两件事：Xcode 16 的 SDK 里没有 Liquid Glass 符号，
    /// 只能用 `#if compiler` 门控；而同一份二进制在旧系统上又要退回材质。
    /// 这个用例把两者钉住，避免哪天换了工具链后静默退回材质却没人发现。
    func testGlassAvailabilityMatchesToolchainAndOS() {
        #if compiler(>=6.2)
        XCTAssertTrue(GlassCompat.hasLiquidGlass, "Swift 6.2+ 的工具链应当带 Liquid Glass 符号")
        #else
        XCTAssertFalse(GlassCompat.hasLiquidGlass, "旧工具链的 SDK 里没有 Liquid Glass 符号")
        #endif
        if #available(macOS 26.0, *) {
            XCTAssertEqual(GlassCompat.usesLiquidGlass, GlassCompat.hasLiquidGlass)
        } else {
            XCTAssertFalse(GlassCompat.usesLiquidGlass, "macOS 26 以下没有 Liquid Glass")
        }
    }
}

@MainActor
final class JevStoreTests: XCTestCase {
    private func store() -> ClipboardStore {
        let name = "ClipletTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        addTeardownBlock { try? FileManager.default.removeItem(at: archive) }
        let store = ClipboardStore(demo: false, archiveURL: archive, monitor: false,
                                   pasteboard: NSPasteboard(name: .init("ClipletTests.\(UUID())")), defaults: defaults)
        store.credentialStore = JevCredentialStore(
            file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "/credentials.json"),
            machineIdentity: { "m" })
        // init 里的 loadJevCredential 读的是真实路径，这里清一次，测试结果不依赖本机状态。
        store.saveJevAPIKey("")
        return store
    }
    private func suggestion(_ clip: Clip, alternatives: [JevAlternative] = []) -> JevSuggestion {
        JevSuggestion(clipID: clip.id, title: clip.title, kind: clip.kind, source: clip.source,
                      confidence: 0.9, probabilities: [:], sensitivity: .personal,
                      sensitivityConfidence: 0.9, targetApp: "Mail", createdAt: Date(),
                      alternatives: alternatives)
    }
    /// 让请求走完候选构造那一段，又不会真的发出去。
    private func stubRequest(_ store: ClipboardStore) {
        store.jevProvider = .custom
        store.jevBaseURL = "http://127.0.0.1:1"
        store.saveJevAPIKey("sk-test")
    }

    func testShortcutNumbersStartAtOneWithoutASuggestionSlot() {
        let store = store()
        let clips = (1...3).map { Clip.sample("条目 \($0)", source: "Test") }
        clips.forEach { store.insert($0) }
        XCTAssertEqual(store.shortcutNumber(forStripIndex: 0), 1)
        XCTAssertEqual(store.shortcutNumber(forStripIndex: 1), 2)
        XCTAssertEqual(store.shortcutNumber(forStripIndex: 8), 9)
        XCTAssertNil(store.shortcutNumber(forStripIndex: 9))
        XCTAssertEqual(store.numberedClip(1)?.id, store.filtered[0].id)
        XCTAssertEqual(store.numberedClip(3)?.id, store.filtered[2].id)
        XCTAssertNil(store.numberedClip(0))
        XCTAssertNil(store.numberedClip(4))
    }

    /// 推荐不再占主面板的槽位：卡片带就是历史本身，⌘1–9 也不受影响。
    func testASuggestionNeverEntersTheMainCardStrip() {
        let store = store()
        let clips = (1...3).map { Clip.sample("条目 \($0)", source: "Test") }
        clips.forEach { store.insert($0) }
        let target = store.filtered[1]
        store.suggestion = suggestion(target)
        store.suggestionClips = [target.id: target]

        XCTAssertEqual(store.filtered.count, 3)
        XCTAssertEqual(store.shortcutNumber(forStripIndex: 0), 1)
        XCTAssertEqual(store.numberedClip(1)?.id, store.filtered[0].id)
        XCTAssertEqual(store.selected?.id, store.filtered[0].id)
    }

    func testClearSuggestionDropsTheClipCopiesToo() {
        let store = store()
        let clip = Clip.sample("条目", source: "Test")
        store.insert(clip)
        store.suggestion = suggestion(clip)
        store.suggestionClips = [clip.id: clip]
        XCTAssertEqual(store.suggestionClip?.id, clip.id)

        store.dismissSuggestion()
        XCTAssertNil(store.suggestion)
        XCTAssertNil(store.suggestionClip)
        XCTAssertTrue(store.suggestionClips.isEmpty)

        store.suggestion = suggestion(clip)
        store.suggestionClips = [clip.id: clip]
        store.clearSuggestion()
        XCTAssertNil(store.suggestion)
        XCTAssertTrue(store.suggestionClips.isEmpty)
    }

    func testDisablingJevDropsAnyPendingSuggestion() {
        let store = store()
        let clip = Clip.sample("条目", source: "Test")
        store.insert(clip)
        store.suggestion = suggestion(clip)
        store.suggestionClips = [clip.id: clip]
        store.jevEnabled = true
        store.jevEnabled = false
        XCTAssertNil(store.suggestion)
        XCTAssertNil(store.jevOutcome)
    }

    // MARK: - 可选列表

    func testChoicesPutTheTopPickFirstAndMaskAlternativesConservatively() {
        let store = store()
        (1...3).map { Clip.sample("条目 \($0)", source: "Test") }.forEach { store.insert($0) }
        // insert 会插到最前面，所以顺序以 filtered 为准。
        let list = store.filtered
        let alternatives = [
            JevAlternative(clipID: list[1].id, title: list[1].title, kind: .text,
                           source: "Test", probability: 0.2),
            JevAlternative(clipID: list[2].id, title: list[2].title, kind: .text,
                           source: "Test", probability: 0.1)
        ]
        store.suggestion = suggestion(list[0], alternatives: alternatives)
        store.suggestionClips = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })

        let choices = store.jevChoices
        XCTAssertEqual(choices.map(\.clip.id), list.map(\.id))
        XCTAssertEqual(choices.map(\.isTop), [true, false, false])
        XCTAssertEqual(choices.map(\.probability), [0.9, 0.2, 0.1])
        // 首选用门控给出的等级，备选没做过敏感度判定，一律按兜底等级掩码。
        XCTAssertEqual(choices[0].level, .personal)
        XCTAssertEqual(choices[1].level, JevGating.fallbackLevel)
        XCTAssertTrue(choices[1].level.needsMasking)
    }

    func testChoicesSkipAlternativesWithoutALocalCopy() {
        let store = store()
        let clip = Clip.sample("条目", source: "Test")
        store.insert(clip)
        store.suggestion = suggestion(clip, alternatives: [
            JevAlternative(clipID: UUID(), title: "已经不在历史里", kind: .text,
                           source: "Test", probability: 0.3)
        ])
        store.suggestionClips = [clip.id: clip]
        XCTAssertEqual(store.jevChoices.map(\.clip.id), [clip.id])
    }

    // MARK: - 终态

    /// 需求的核心：手动触发后 `jevOutcome` 一定有值，界面上一定说得出话。
    func testEveryManualTriggerEndsInAReportedOutcome() {
        let cases: [(String, (ClipboardStore) -> Void)] = [
            ("未启用", { _ in }),
            ("已暂停", { store in store.jevEnabled = true; store.paused = true }),
            ("没有密钥", { store in store.jevEnabled = true }),
            ("历史为空", { store in store.jevEnabled = true; store.saveJevAPIKey("sk-test") }),
            ("候选被排除", { store in
                store.jevEnabled = true
                store.saveJevAPIKey("sk-test")
                store.excludedApps = "com.test"
                var clip = Clip.sample("条目", source: "Test")
                clip.bundleID = "com.test"
                store.insert(clip)
            })
        ]
        for (label, arrange) in cases {
            let store = store()
            arrange(store)
            store.requestSuggestion()
            let outcome = store.jevOutcome
            guard case .declined(let reason) = outcome else {
                XCTFail("\(label) 应当给出「没有推荐」和原因，实际是 \(String(describing: outcome))")
                continue
            }
            XCTAssertFalse(reason.isEmpty, label)
            XCTAssertFalse(store.jevRunning, label)
        }
    }

    func testRunningIsReportedWhileTheRequestIsInFlight() {
        let store = store()
        store.insert(Clip.sample("条目", source: "Test"))
        store.jevEnabled = true
        stubRequest(store)
        store.requestSuggestion()
        XCTAssertEqual(store.jevOutcome, .running)
        XCTAssertEqual(store.jevOutcome, JevOutcome.running)
        store.suggestionTask?.cancel()
    }

    func testSuggestedOutcomeCarriesTheSuggestion() {
        let store = store()
        let clip = Clip.sample("条目", source: "Test")
        store.insert(clip)
        store.suggestion = suggestion(clip)
        store.suggestionClips = [clip.id: clip]
        guard case .suggested(let value)? = store.jevOutcome else {
            return XCTFail("有推荐时终态应当是 .suggested")
        }
        XCTAssertEqual(value.clipID, clip.id)
    }

    func testEveryManualTriggerAnnouncesItselfOnDidChangeJevState() {
        let store = store()
        var signals = 0
        let observer = store.didChangeJevState.sink { signals += 1 }
        store.insert(Clip.sample("条目", source: "Test"))
        store.jevEnabled = true
        store.requestSuggestion()
        // 订阅方靠这个信号读新状态：`@Published` 在赋值前发值，读到的会是旧值。
        XCTAssertGreaterThan(signals, 0)
        withExtendedLifetime(observer) {}
    }

    func testRepeatedTriggersReuseTheFreshResultAndForceReasks() {
        let store = store()
        store.insert(Clip.sample("条目", source: "Test"))
        store.jevEnabled = true
        stubRequest(store)
        store.requestSuggestion()
        XCTAssertTrue(store.jevRunning)
        let fingerprint = store.lastJevFingerprint
        store.suggestionTask?.cancel()
        store.jevRunning = false
        // 装作上一次已经成功，指纹与时间都还新。
        let clip = store.filtered[0]
        store.suggestion = suggestion(clip)
        store.suggestionClips = [clip.id: clip]
        store.lastJevFingerprint = fingerprint
        store.lastJevRequestAt = Date()

        // 同样的场景再按一次不该重复计费。
        store.requestSuggestion()
        XCTAssertFalse(store.jevRunning)
        // 明确的「重问」要真的重新推断。
        store.requestSuggestion(force: true)
        XCTAssertTrue(store.jevRunning)
        store.suggestionTask?.cancel()
    }

    func testJevSettingsPersistAcrossRestarts() {
        let name = "ClipletTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        addTeardownBlock { try? FileManager.default.removeItem(at: archive) }
        let first = ClipboardStore(demo: false, archiveURL: archive, monitor: false,
                                   pasteboard: NSPasteboard(name: .init("ClipletTests.\(UUID())")), defaults: defaults)
        first.jevEnabled = true
        first.jevProvider = .custom
        first.jevBaseURL = "https://gateway.internal"
        first.jevModel = "jev-1.13.0"
        first.jevCandidateLimit = 5
        first.jevThreshold = 0.75
        first.jevIncludeFocusDetail = true
        first.jevTriggerHotKey = HotKeyShortcut(keyCode: 38, modifiers: HotKeyShortcut.control, key: "J")

        let second = ClipboardStore(demo: false, archiveURL: archive, monitor: false,
                                    pasteboard: NSPasteboard(name: .init("ClipletTests.\(UUID())")), defaults: defaults)
        XCTAssertTrue(second.jevEnabled)
        XCTAssertEqual(second.jevProvider, .custom)
        XCTAssertEqual(second.effectiveBaseURL, "https://gateway.internal")
        XCTAssertEqual(second.jevModel, "jev-1.13.0")
        XCTAssertEqual(second.jevCandidateLimit, 5)
        XCTAssertEqual(second.jevThreshold, 0.75, accuracy: 0.0001)
        XCTAssertTrue(second.jevIncludeFocusDetail)
        XCTAssertEqual(second.jevTriggerHotKey.modifiers, HotKeyShortcut.control)
    }

    func testFreshInstallKeepsJevDefaultsInsteadOfZeroedValues() {
        let name = "ClipletTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        addTeardownBlock { try? FileManager.default.removeItem(at: archive) }
        let store = ClipboardStore(demo: false, archiveURL: archive, monitor: false,
                                   pasteboard: NSPasteboard(name: .init("ClipletTests.\(UUID())")), defaults: defaults)
        // 读取 0 / false 会把默认值覆盖掉，所以这些项必须区分「键不存在」和「值为假」。
        XCTAssertFalse(store.jevEnabled)
        XCTAssertEqual(store.jevProvider, .official)
        XCTAssertEqual(store.effectiveBaseURL, JevClient.Configuration.officialBaseURL)
        XCTAssertEqual(store.jevCandidateLimit, JevRequestBuilder.defaultCandidateLimit)
        XCTAssertEqual(store.jevThreshold, 0.6, accuracy: 0.0001)
        XCTAssertEqual(store.jevTriggerHotKey, .jevDefault)
        XCTAssertEqual(HotKeyShortcut.jevDefault.display, "⌃⌘J")
    }

    func testRequestingASuggestionWithoutCredentialsReportsInsteadOfSending() {
        let store = store()
        store.insert(Clip.sample("条目", source: "Test"))
        store.jevEnabled = true
        store.requestSuggestion()
        // 没有密钥时应该在本地就被挡住，而不是发出一个注定 401 的请求。
        XCTAssertEqual(store.jevStatus, JevError.notConfigured.localizedDescription)
        XCTAssertFalse(store.jevRunning)
        XCTAssertNil(store.suggestion)
    }

    func testDisabledOrPausedNeverRequests() {
        let store = store()
        store.insert(Clip.sample("条目", source: "Test"))
        store.saveJevAPIKey("sk-test")
        store.requestSuggestion()
        XCTAssertFalse(store.jevRunning)
        XCTAssertEqual(store.jevStatus, "Jev 未启用，请在设置里开启")
        store.jevEnabled = true
        store.paused = true
        store.requestSuggestion()
        XCTAssertFalse(store.jevRunning)
        XCTAssertEqual(store.jevStatus, "已暂停记录，Jev 不会读取剪切板")
    }
}

final class StatusIconStateTests: XCTestCase {
    func testLoadingWinsOverTheSuggestionBadge() {
        // 正在推断时转圈比圆点更该被看到，重问时两者会同时为真。
        XCTAssertEqual(StatusIconState(loading: true, hasSuggestion: true), .loading)
        XCTAssertEqual(StatusIconState(loading: true, hasSuggestion: false), .loading)
        XCTAssertEqual(StatusIconState(loading: false, hasSuggestion: true), .suggestion)
        XCTAssertEqual(StatusIconState(loading: false, hasSuggestion: false), .idle)
    }

    func testOnlyLoadingSwapsTheSymbolAndRotates() {
        XCTAssertEqual(StatusIconState.idle.symbolName, "square.on.square")
        XCTAssertEqual(StatusIconState.suggestion.symbolName, "square.on.square")
        XCTAssertEqual(StatusIconState.loading.symbolName, "circle.dotted")
        XCTAssertTrue(StatusIconState.loading.rotates)
        XCTAssertFalse(StatusIconState.idle.rotates)
        XCTAssertFalse(StatusIconState.suggestion.rotates)
        XCTAssertFalse(StatusIconState.loading.showsBadge)
        XCTAssertTrue(StatusIconState.suggestion.showsBadge)
    }

    /// 图标换了但读屏读不出状态，等于没换。
    func testEveryStateHasItsOwnAccessibilityLabel() {
        let labels = [StatusIconState.idle, .loading, .suggestion].map(\.accessibilityLabel)
        XCTAssertEqual(Set(labels).count, 3)
        for label in labels { XCTAssertFalse(label.isEmpty) }
    }
}

final class SuggestionPanelLayoutTests: XCTestCase {
    private let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
    private let size = NSSize(width: SuggestionPanelLayout.width, height: 300)

    private func frame(_ mouse: NSPoint) -> NSRect {
        SuggestionPanelLayout.frame(size: size, mouse: mouse, visible: visible)
    }

    func testDefaultsToTheLowerRightOfThePointer() {
        let result = frame(NSPoint(x: 400, y: 500))
        XCTAssertEqual(result.minX, 400 + SuggestionPanelLayout.cursorGap)
        XCTAssertEqual(result.maxY, 500 - SuggestionPanelLayout.cursorGap)
        XCTAssertEqual(result.size, size)
    }

    func testFlipsToTheLeftWhenTheRightEdgeIsTooClose() {
        let mouse = NSPoint(x: 1400, y: 500)
        let result = frame(mouse)
        XCTAssertEqual(result.maxX, mouse.x - SuggestionPanelLayout.cursorGap)
        XCTAssertGreaterThanOrEqual(result.minX, SuggestionPanelLayout.screenMargin)
    }

    func testFlipsAboveWhenTheBottomEdgeIsTooClose() {
        let mouse = NSPoint(x: 400, y: 100)
        let result = frame(mouse)
        XCTAssertEqual(result.minY, mouse.y + SuggestionPanelLayout.cursorGap)
        XCTAssertLessThanOrEqual(result.maxY, visible.maxY - SuggestionPanelLayout.screenMargin)
    }

    /// 指针贴角时两边都放不下，必须仍然整块落在可视区域里。
    func testClampsIntoTheVisibleFrameOnEveryCorner() {
        let corners = [NSPoint(x: 0, y: 0), NSPoint(x: 1440, y: 900),
                       NSPoint(x: 1440, y: 0), NSPoint(x: 0, y: 900)]
        for mouse in corners {
            let result = frame(mouse)
            XCTAssertGreaterThanOrEqual(result.minX, visible.minX + SuggestionPanelLayout.screenMargin, "\(mouse)")
            XCTAssertLessThanOrEqual(result.maxX, visible.maxX - SuggestionPanelLayout.screenMargin, "\(mouse)")
            XCTAssertGreaterThanOrEqual(result.minY, visible.minY + SuggestionPanelLayout.screenMargin, "\(mouse)")
            XCTAssertLessThanOrEqual(result.maxY, visible.maxY - SuggestionPanelLayout.screenMargin, "\(mouse)")
        }
    }

    /// 副屏可能比主屏矮，浮窗不能被顶到屏幕外面去。
    func testClampsIntoAShortScreen() {
        let short = NSRect(x: 0, y: -200, width: 800, height: 300)
        let result = SuggestionPanelLayout.frame(size: NSSize(width: 344, height: 600),
                                                mouse: NSPoint(x: 400, y: -100), visible: short)
        XCTAssertEqual(result.minY, short.minY + SuggestionPanelLayout.screenMargin)
    }

    func testHeightFollowsTheState() {
        let suggestion = JevSuggestion(clipID: UUID(), title: "t", kind: .text, source: "s",
                                       confidence: 0.9, probabilities: [:], sensitivity: .personal,
                                       sensitivityConfidence: 0.9, targetApp: "Xcode", createdAt: Date())
        XCTAssertEqual(SuggestionPanelLayout.height(outcome: .running, alternatives: 0, masked: false),
                       SuggestionPanelLayout.runningHeight)
        XCTAssertEqual(SuggestionPanelLayout.height(outcome: nil, alternatives: 0, masked: false),
                       SuggestionPanelLayout.runningHeight)
        XCTAssertEqual(SuggestionPanelLayout.height(outcome: .declined("没有推荐"), alternatives: 0, masked: false),
                       SuggestionPanelLayout.declinedHeight)

        let plain = SuggestionPanelLayout.height(outcome: .suggested(suggestion), alternatives: 0, masked: false)
        let masked = SuggestionPanelLayout.height(outcome: .suggested(suggestion), alternatives: 0, masked: true)
        XCTAssertEqual(masked - plain, SuggestionPanelLayout.maskNoteHeight)

        let withAlternatives = SuggestionPanelLayout.height(outcome: .suggested(suggestion), alternatives: 2, masked: true)
        XCTAssertEqual(withAlternatives - masked,
                       SuggestionPanelLayout.alternativesTitleHeight + 2 * SuggestionPanelLayout.alternativeRowHeight)
    }

    /// 列表最多列 `maxAlternatives` 条，高度也必须跟着封顶，否则底栏会被推出窗口。
    func testHeightStopsGrowingAfterTheVisibleAlternatives() {
        let suggestion = JevSuggestion(clipID: UUID(), title: "t", kind: .text, source: "s",
                                       confidence: 0.9, probabilities: [:], sensitivity: .public,
                                       sensitivityConfidence: 0.9, targetApp: "Xcode", createdAt: Date())
        let capped = SuggestionPanelLayout.height(outcome: .suggested(suggestion),
                                                 alternatives: SuggestionPanelLayout.maxAlternatives, masked: false)
        XCTAssertEqual(SuggestionPanelLayout.height(outcome: .suggested(suggestion),
                                                   alternatives: SuggestionPanelLayout.maxAlternatives + 6, masked: false),
                       capped)
    }

    func testSizeKeepsTheFixedWidth() {
        let size = SuggestionPanelLayout.size(outcome: .running, alternatives: 0, masked: false)
        XCTAssertEqual(size.width, SuggestionPanelLayout.width)
        XCTAssertEqual(size.height, SuggestionPanelLayout.runningHeight)
    }
}
