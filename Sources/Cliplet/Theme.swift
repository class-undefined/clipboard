import SwiftUI
import AppKit

enum Theme {
    static let ink = Color(nsColor: .labelColor)
    static let muted = Color(nsColor: .secondaryLabelColor)
    static let card = Color(nsColor: .controlBackgroundColor)
    static let panel = Color(nsColor: .windowBackgroundColor)
    static let separator = Color(nsColor: .separatorColor)
    static let headerInk = Color(hex: "302C39")
    static let codeInk = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.79, green: 0.72, blue: 0.92, alpha: 1)
            : NSColor(srgbRed: 0.40, green: 0.31, blue: 0.52, alpha: 1)
    })
    static let accent = Color(hex: "E87877")
    static let boardColors: [Color] = [Color(hex: "A99BDD"), Color(hex: "80B5A0"), Color(hex: "E5AB73"), Color(hex: "82ADD3"), Color(hex: "DC94AD")]
    static func color(_ kind: ClipKind) -> Color {
        switch kind {
        case .text: return Color(hex: "DF9699")
        case .link: return Color(hex: "80A9CC")
        case .code: return Color(hex: "A899CB")
        case .image: return Color(hex: "82B59F")
        case .file: return Color(hex: "D9AB79")
        case .color: return Color(hex: "D59A8D")
        }
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let value = UInt64(cleaned, radix: 16) ?? 0
        let shift = cleaned.count == 8 ? 8 : 0
        self.init(.sRGB, red: Double((value >> (16 + shift)) & 255) / 255,
                  green: Double((value >> (8 + shift)) & 255) / 255,
                  blue: Double((value >> shift) & 255) / 255, opacity: 1)
    }
}

struct Keycap: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 10, weight: .medium, design: .rounded))
            .padding(.horizontal, 5).padding(.vertical, 3)
            .background(Theme.card.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.separator, lineWidth: 0.5))
    }
}

enum PanelLayout {
    static let height: CGFloat = 408
    static let inset: CGFloat = 28
    static let cardWidth: CGFloat = 244
    static let cardHeight: CGFloat = 264

    static func frame(screen: NSRect, visible: NSRect) -> NSRect {
        NSRect(x: screen.minX, y: visible.minY, width: screen.width,
               height: min(height, visible.height))
    }
}

/// Behind-window material samples the desktop, including in a borderless panel.
struct PanelMaterial: NSViewRepresentable {
    var opaque: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .underWindowBackground
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.isHidden = opaque
    }
}

struct GlassControls<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 12) { content }
        } else {
            content
        }
    }
}

struct GlassControlSurface: ViewModifier {
    var cornerRadius: CGFloat = 18
    var enabled = true
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.demoReducedEffects) private var demoReducedEffects
    private var reduceTransparency: Bool { systemReduceTransparency || demoReducedEffects }

    @ViewBuilder func body(content: Content) -> some View {
        if !enabled {
            content
        } else if reduceTransparency {
            content.background(Theme.card, in: RoundedRectangle(cornerRadius: cornerRadius))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(Theme.separator, lineWidth: 0.5))
        } else if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(Theme.separator, lineWidth: 0.5))
        }
    }
}

/// Preview-only overrides let visual QA exercise accessibility without changing system settings.
private struct DemoReducedEffectsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var demoReducedEffects: Bool {
        get { self[DemoReducedEffectsKey.self] }
        set { self[DemoReducedEffectsKey.self] = newValue }
    }
}

struct QuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.55 : 1)
            .contentShape(Rectangle())
    }
}
