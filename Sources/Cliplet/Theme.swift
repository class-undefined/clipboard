import SwiftUI

enum Theme {
    static let ink = Color(hex: "35343B")
    static let muted = Color(hex: "939198")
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
            .background(.white.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.black.opacity(0.07), lineWidth: 0.5))
    }
}

struct QuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.55 : 1)
            .contentShape(Rectangle())
    }
}
