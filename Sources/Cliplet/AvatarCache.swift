import AppKit
import Combine

/// A stale image stays visible while refreshing; failed requests never replace it.
@MainActor
final class AvatarCache: ObservableObject {
    struct Entry: Codable {
        let data: Data
        let fetchedAt: Date
    }
    static let lifetime: TimeInterval = 7 * 24 * 60 * 60
    @Published private(set) var image: NSImage?
    private let file: URL
    private let fetch: () async throws -> Data
    private var loading = false

    init(file: URL? = nil, fetch: @escaping () async throws -> Data = AvatarCache.download) {
        self.file = file ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cliplet/github-avatar.json")
        self.fetch = fetch
    }

    func load(now: Date = Date()) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if let data = try? Data(contentsOf: file), let entry = try? JSONDecoder().decode(Entry.self, from: data),
           let cached = NSImage(data: entry.data) {
            image = cached
            let age = now.timeIntervalSince(entry.fetchedAt)
            if age >= 0 && age < Self.lifetime { return }
        }
        do {
            let data = try await fetch()
            guard data.count <= 2_000_000, let downloaded = NSImage(data: data) else { return }
            image = downloaded
            let entry = Entry(data: data, fetchedAt: now)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entry).write(to: file, options: .atomic)
        } catch { /* Keep stale cache or the neutral placeholder when offline. */ }
    }

    nonisolated static func download() async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: URL(string: "https://github.com/class-undefined.png?size=160")!)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.mimeType?.hasPrefix("image/") == true else { throw URLError(.badServerResponse) }
        return data
    }
}
