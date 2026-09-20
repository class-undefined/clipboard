import Foundation

/// TypeSafe System One 客户端。`POST {base}/v1/systemone`，Bearer 鉴权。
/// 官方与自建网关共用同一份协议，只有服务地址不同。
final class JevClient {
    struct Configuration: Equatable {
        var baseURL: String
        var apiKey: String
        var model: String

        static let officialBaseURL = "https://api.typesafe.ai"
        static let defaultModel = "jev-latest"

        var trimmedBaseURL: String { baseURL.trimmingCharacters(in: .whitespacesAndNewlines) }
        var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
        var trimmedModel: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }

        var isConfigured: Bool {
            !trimmedBaseURL.isEmpty && !trimmedKey.isEmpty && !trimmedModel.isEmpty
        }
    }

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let configuration: Configuration
    private let transport: Transport
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let maxRetries: Int

    init(configuration: Configuration,
         transport: @escaping Transport = JevClient.liveTransport,
         sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
         maxRetries: Int = 2) {
        self.configuration = configuration
        self.transport = transport
        self.sleep = sleep
        self.maxRetries = max(0, maxRetries)
    }

    // MARK: - 地址

    /// 允许填 `https://api.typesafe.ai`、`https://api.typesafe.ai/` 或带 `/v1` 的完整前缀。
    static func endpoint(base: String, path: String) -> URL? {
        var value = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard !value.isEmpty, URL(string: value)?.host != nil else { return nil }
        if !value.lowercased().hasSuffix("/v1") { value += "/v1" }
        return URL(string: value + "/" + path)
    }

    // MARK: - 请求

    func suggest(context: JevRequestBuilder.Context, candidates: [JevCandidate],
                 threshold: Double) async throws -> JevDecision {
        guard configuration.isConfigured else { throw JevError.notConfigured }
        let request = JevRequestBuilder.request(context: context, candidates: candidates,
                                                model: configuration.trimmedModel)
        let response: JevResponse = try await send(request, path: "systemone")
        return JevGating.evaluate(response: response, candidates: candidates,
                                  context: context, threshold: threshold)
    }

    /// 用于设置页「测试连接」与「拉取模型列表」。
    func listModels() async throws -> [JevModelCard] {
        guard configuration.isConfigured else { throw JevError.notConfigured }
        guard let url = Self.endpoint(base: configuration.trimmedBaseURL, path: "models") else {
            throw JevError.invalidURL(configuration.trimmedBaseURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(configuration.trimmedKey)", forHTTPHeaderField: "Authorization")
        let data = try await perform(request)
        do { return try JSONDecoder().decode(JevModelList.self, from: data).models }
        catch { throw JevError.decoding(error.localizedDescription) }
    }

    private func send<Body: Encodable, Result: Decodable>(_ body: Body, path: String) async throws -> Result {
        guard let url = Self.endpoint(base: configuration.trimmedBaseURL, path: path) else {
            throw JevError.invalidURL(configuration.trimmedBaseURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(configuration.trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do { request.httpBody = try encoder.encode(body) }
        catch { throw JevError.decoding(error.localizedDescription) }
        let data = try await perform(request)
        do { return try JSONDecoder().decode(Result.self, from: data) }
        catch { throw JevError.decoding(error.localizedDescription) }
    }

    /// 429 / 529 与服务端错误按指数退避重试，并遵守 `retry-after`。
    private func perform(_ request: URLRequest) async throws -> Data {
        var attempt = 0
        while true {
            do {
                let (data, response) = try await transport(request)
                guard let http = response as? HTTPURLResponse else { throw JevError.transport("响应缺少 HTTP 状态") }
                if (200..<300).contains(http.statusCode) { return data }
                let error = Self.mapStatus(http.statusCode, body: data, headers: http)
                guard error.isRetryable, attempt < maxRetries else { throw error }
                attempt += 1
                try await backoff(attempt: attempt, error: error)
            } catch let error as JevError {
                guard error.isRetryable, attempt < maxRetries else { throw error }
                attempt += 1
                try await backoff(attempt: attempt, error: error)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // URLSession 的传输失败也重试一次，覆盖瞬时断网。
                guard attempt < maxRetries else { throw JevError.transport(error.localizedDescription) }
                attempt += 1
                await sleep(Self.delay(attempt: attempt))
            }
        }
    }

    private func backoff(attempt: Int, error: JevError) async throws {
        if case .rateLimited(let retryAfter) = error, let retryAfter, retryAfter > 0 {
            await sleep(min(retryAfter, 30))
            return
        }
        await sleep(Self.delay(attempt: attempt))
    }

    private static func delay(attempt: Int) -> TimeInterval {
        min(0.5 * pow(2, Double(attempt - 1)), 8)
    }

    static func mapStatus(_ status: Int, body: Data, headers: HTTPURLResponse?) -> JevError {
        switch status {
        case 401: return .unauthorized
        case 422: return .invalidRequest(detail(from: body) ?? "请求体校验失败")
        case 429:
            let retryAfter = headers?.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init)
            return .rateLimited(retryAfter: retryAfter)
        case 529: return .overloaded
        default: return .server(status: status)
        }
    }

    /// 422 的响应体会指出出错字段，取出来给用户看。
    private static func detail(from body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        for key in ["detail", "message", "error"] {
            if let value = object[key] as? String { return String(value.prefix(200)) }
        }
        return nil
    }

    @Sendable
    nonisolated static func liveTransport(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }
}
