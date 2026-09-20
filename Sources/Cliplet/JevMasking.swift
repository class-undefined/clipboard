import AppKit
import CoreImage

/// 掩码只作用于**展示**：卡片与浮窗看到的是掩码后的预览，
/// `ClipboardStore.copy()` 写回剪切板的始终是原始 payload。
enum JevMasking {
    static let fill = "▓"

    // MARK: - 文本

    /// 保留首尾、中间替换为掩码串。太短的内容整体掩掉，避免「保留首尾」等于没掩。
    static func reduce(_ text: String, head: Double, tail: Double, minRun: Int = 6) -> String {
        let characters = Array(text)
        let count = characters.count
        guard count > 0 else { return text }
        let headCount = Int(Double(count) * head)
        let tailCount = Int(Double(count) * tail)
        let maskedCount = count - headCount - tailCount
        guard maskedCount >= minRun else {
            return String(repeating: fill, count: max(minRun, min(count, 12)))
        }
        let headText = String(characters[0..<headCount])
        let tailText = tailCount > 0 ? String(characters[(count - tailCount)...]) : ""
        return headText + String(repeating: fill, count: min(maskedCount, 24)) + tailText
    }

    /// 掩掉形如 `key=value` 的敏感字段值、长随机串与数字串。
    static func maskSecretRuns(_ text: String) -> String {
        let keywords = "password|passwd|pwd|secret|token|api[_-]?key|apikey|access[_-]?key"
            + "|authorization|bearer|credential|private[_-]?key|session[_-]?id"
        var result = text.replacingOccurrences(
            of: "(?i)(\(keywords))(\"?\\s*[:=]\\s*\"?)([^\\s\"',;]{2,})",
            with: "$1$2\(fill)\(fill)\(fill)",
            options: .regularExpression)
        // 同时含字母与数字的长串是典型的密钥/令牌形态。
        result = maskMatches(in: result, pattern: "(?=[A-Za-z0-9_-]*[0-9])(?=[A-Za-z0-9_-]*[A-Za-z])[A-Za-z0-9_-]{12,}")
        result = maskMatches(in: result, pattern: "[0-9]{6,}")
        return result
    }

    private static func maskMatches(in text: String, pattern: String, cap: Int = 24) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var result = text
        // 倒序替换：后面的替换不会让前面已算好的 range 失效。
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: String(repeating: fill, count: min(result[range].count, cap)))
        }
        return result
    }

    static func maskText(_ text: String, level: MaskLevel) -> String {
        switch level {
        case .public:
            return text
        case .personal:
            return reduce(text, head: 0.4, tail: 0.2)
        case .financial:
            return reduce(maskMatches(in: text, pattern: "[0-9]{4,}"), head: 0.4, tail: 0.2)
        case .credential:
            return reduce(maskSecretRuns(text), head: 0.25, tail: 0.1)
        }
    }

    // MARK: - 链接

    static func maskLink(_ text: String, level: MaskLevel) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard level.needsMasking,
              let url = URL(string: trimmed),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return text }
        let host = components.host ?? ""
        let maskedHost = level == .credential ? maskHost(host) : host
        let maskedPath = components.path.split(separator: "/", omittingEmptySubsequences: false)
            .map { segment -> String in
                let value = String(segment)
                guard !value.isEmpty else { return value }
                return reduce(value, head: level == .credential ? 0 : 0.4, tail: 0, minRun: 4)
            }
            .joined(separator: "/")
        var result = "\(components.scheme ?? "https")://\(maskedHost)\(maskedPath)"
        if let items = components.queryItems, !items.isEmpty {
            result += "?" + items.map { "\($0.name)=\(fill)\(fill)\(fill)" }.joined(separator: "&")
        }
        if components.fragment != nil { result += "#\(fill)\(fill)\(fill)" }
        return result
    }

    /// 保留首字符与顶级域，中间掩掉：`figma.com` → `f▓▓▓▓.com`。
    private static func maskHost(_ host: String) -> String {
        guard let dot = host.lastIndex(of: ".") else { return reduce(host, head: 0.2, tail: 0, minRun: 4) }
        let name = String(host[host.startIndex..<dot])
        let suffix = String(host[dot...])
        guard name.count > 1 else { return host }
        return String(name.prefix(1)) + String(repeating: fill, count: min(name.count - 1, 8)) + suffix
    }

    // MARK: - 文件名

    /// 保留扩展名，掩掉主名：`Q3-预算表.xlsx` → `Q▓▓▓.xlsx`。
    static func maskFileName(_ name: String, level: MaskLevel) -> String {
        guard level.needsMasking else { return name }
        let url = URL(fileURLWithPath: name)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        let masked = reduce(stem, head: level == .credential ? 0 : 0.25, tail: 0, minRun: 3)
        return ext.isEmpty ? masked : "\(masked).\(ext)"
    }

    // MARK: - 图片

    /// 个人隐私用高斯模糊，凭据/财务用像素化；两者都叠加不透明遮罩由视图层绘制。
    static func maskImage(_ image: NSImage, level: MaskLevel) -> NSImage? {
        guard level.needsMasking else { return image }
        guard let tiff = image.tiffRepresentation, let input = CIImage(data: tiff) else { return nil }
        let extent = input.extent
        guard extent.width > 1, extent.height > 1 else { return nil }
        let output: CIImage
        switch level {
        case .public:
            return image
        case .personal:
            output = input.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(8, extent.width / 40)])
                .cropped(to: extent)
        case .credential, .financial:
            output = input.applyingFilter("CIPixellate", parameters: [
                kCIInputScaleKey: max(12, extent.width / 14),
                kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY)
            ]).cropped(to: extent)
        }
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(output, from: extent) else { return nil }
        return NSImage(cgImage: cgImage, size: image.size)
    }

    // MARK: - 按类型分发

    /// 卡片标题：文件掩文件名，链接掩地址，其余走文本规则。
    static func maskTitle(_ title: String, kind: ClipKind, level: MaskLevel) -> String {
        switch kind {
        case .file: return maskFileName(title, level: level)
        case .link: return maskLink(title, level: level)
        case .image, .color: return title
        case .text, .code: return maskText(title, level: level)
        }
    }

    /// 卡片正文。
    static func maskBody(_ text: String, kind: ClipKind, level: MaskLevel) -> String {
        switch kind {
        case .link: return maskLink(text, level: level)
        case .image, .file: return text
        case .text, .code, .color: return maskText(text, level: level)
        }
    }
}
