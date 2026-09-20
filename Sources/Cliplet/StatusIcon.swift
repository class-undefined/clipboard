import AppKit
import Symbols

/// 菜单栏图标的三种外观。加载优先于推荐圆点：正在推断时转圈比圆点更该被看到。
enum StatusIconState: Equatable {
    case idle
    case loading
    case suggestion

    init(loading: Bool, hasSuggestion: Bool) {
        if loading {
            self = .loading
        } else {
            self = hasSuggestion ? .suggestion : .idle
        }
    }

    var symbolName: String {
        switch self {
        case .idle, .suggestion: return "square.on.square"
        case .loading: return "circle.dotted"
        }
    }

    var showsBadge: Bool { self == .suggestion }

    /// 只有加载态旋转；「减少动态效果」打开时连它也不转，靠换图标表达状态。
    var rotates: Bool { self == .loading }

    var accessibilityLabel: String {
        switch self {
        case .idle: return "Cliplet 剪切板"
        case .loading: return "Cliplet 剪切板，Jev 正在推断"
        case .suggestion: return "Cliplet 剪切板，有 Jev 推荐"
        }
    }
}

/// Leave mouse handling with the status button underneath the animated symbol.
final class StatusIconImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 菜单栏图标的唯一所有者：复制反馈、Jev 加载动画、推荐圆点都画在这一处。
/// 之前图标分在 `button.image` 和按钮子视图两边，有推荐时会同时画出两个图标。
@MainActor
final class StatusIcon {
    // App packaging uses Resources; SwiftPM development runs use the module bundle.
    static let soundURL = Bundle.main.url(forResource: "Copy", withExtension: "aiff")
        ?? Bundle.module.url(forResource: "Copy", withExtension: "aiff")

    private let sound = soundURL.flatMap { NSSound(contentsOf: $0, byReference: true) }
    private let button: NSStatusBarButton
    private let symbol = StatusIconImageView()
    private let badge = StatusIconImageView()
    private(set) var state: StatusIconState = .idle

    init(button: NSStatusBarButton) {
        self.button = button
        symbol.translatesAutoresizingMaskIntoConstraints = false
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.image = Self.badgeImage()
        button.image = nil
        button.addSubview(symbol)
        button.addSubview(badge)
        NSLayoutConstraint.activate([
            symbol.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            symbol.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            symbol.widthAnchor.constraint(equalToConstant: 18),
            symbol.heightAnchor.constraint(equalToConstant: 18),
            badge.widthAnchor.constraint(equalToConstant: 6),
            badge.heightAnchor.constraint(equalToConstant: 6),
            // 圆点压在图标右上角并往外探一点，仍在状态栏按钮的范围里。
            badge.centerXAnchor.constraint(equalTo: symbol.trailingAnchor, constant: -2),
            badge.centerYAnchor.constraint(equalTo: symbol.topAnchor, constant: -2)
        ])
        render()
    }

    func apply(_ state: StatusIconState) {
        guard state != self.state else { return }
        self.state = state
        render()
    }

    func play() {
        sound?.stop()
        sound?.volume = CopySoundLevel.currentVolume()
        sound?.play()
        symbol.removeAllSymbolEffects()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            symbol.addSymbolEffect(.pulse)
        } else {
            symbol.addSymbolEffect(.bounce)
        }
    }

    private func render() {
        symbol.removeAllSymbolEffects()
        symbol.image = NSImage(systemSymbolName: state.symbolName,
                               accessibilityDescription: state.accessibilityLabel)
        symbol.setAccessibilityLabel(state.accessibilityLabel)
        badge.isHidden = !state.showsBadge
        guard state.rotates, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // 持续旋转要 macOS 15；最低系统是 macOS 14，旧系统上只换图标不转。
        if #available(macOS 15.0, *) {
            let spin: RotateSymbolEffect = .rotate
            symbol.addSymbolEffect(spin, options: .repeating)
        }
    }

    /// 圆点单独一张图：它不跟着加载动画转。
    private static func badgeImage() -> NSImage {
        let size = NSSize(width: 6, height: 6)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(srgbRed: 0.91, green: 0.47, blue: 0.47, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(origin: .zero, size: size)).fill()
        image.unlockFocus()
        image.isTemplate = false
        return image
    }
}
