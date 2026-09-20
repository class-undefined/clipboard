import Foundation

enum JevProvider: String, CaseIterable, Identifiable {
    case official
    case custom

    var id: String { rawValue }
    var label: String {
        switch self {
        case .official: return "TypeSafe 官方"
        case .custom: return "自定义供应商"
        }
    }
    var detail: String {
        switch self {
        case .official: return JevClient.Configuration.officialBaseURL
        case .custom: return "自建或代理的 TypeSafe 兼容网关"
        }
    }
}

/// 触发来源。手动触发不受最小间隔限制，其余会去重与节流。
enum JevTrigger: Equatable {
    case manual
    case focus
    case panelOpen
}

extension HotKeyShortcut {
    /// 默认的 Jev 手动触发键：⌃⌘J。与面板的 ⇧⌘V 分开注册。
    static let jevDefault = HotKeyShortcut(keyCode: 38, modifiers: control | command, key: "J")
}
