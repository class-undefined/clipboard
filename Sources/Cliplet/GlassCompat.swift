import SwiftUI

/// Liquid Glass (`glassEffect`, `GlassEffectContainer`) 属于 macOS 26 SDK。
/// `#available` 只挡运行期，挡不住编译期——旧 SDK 上这些符号根本不存在，
/// 所以这里用 `#if compiler(>=6.2)` 再做一层编译期分支：Xcode 26 走真实玻璃，
/// 更早的工具链整体回退到 macOS 14 就有的 `.regularMaterial` 方案。
///
/// 两条分支的视觉结果与本次改动前一致。当前工具链是 Xcode 27.0 / Swift 6.4，
/// `compiler(>=6.2)` 成立，所以真实玻璃分支现在是编译期生效的那条；
/// 保留分支是为了旧工具链仍能构建，而不是还有谁在走回退。
enum GlassCompat {
    /// 当前工具链是否带 macOS 26 SDK 的 Liquid Glass 符号。
    static let hasLiquidGlass: Bool = {
        #if compiler(>=6.2)
        return true
        #else
        return false
        #endif
    }()

    /// 只在编译期与运行期都支持时才为真，供测试断言当前构建实际走哪条分支。
    static var usesLiquidGlass: Bool {
        guard hasLiquidGlass else { return false }
        if #available(macOS 26.0, *) { return true }
        return false
    }
}

/// 玻璃控件容器。不支持时直接透传子视图，避免改变布局层级。
struct GlassContainerCompat<Content: View>: View {
    var spacing: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    /// macOS 26 上使用 Liquid Glass，否则回退到常规材质加描边。
    @ViewBuilder
    func glassSurface<S: InsettableShape>(in shape: S, interactive: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if interactive {
                glassEffect(.regular.interactive(), in: shape)
            } else {
                glassEffect(.regular, in: shape)
            }
        } else {
            materialSurface(in: shape)
        }
        #else
        materialSurface(in: shape)
        #endif
    }

    /// macOS 14–15 的控件表面：常规材质 + 系统分隔色描边。
    func materialSurface<S: InsettableShape>(in shape: S) -> some View {
        background(.regularMaterial, in: shape)
            .overlay(shape.strokeBorder(Theme.separator, lineWidth: 0.5))
    }
}
