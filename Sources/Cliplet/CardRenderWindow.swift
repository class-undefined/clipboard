import SwiftUI

/// The real view tree contains the viewport plus a quarter-screen buffer on either side.
/// Very narrow viewports may need one extra slot to include both partially visible edges.
enum CardRenderWindow {
    static let spacing: CGFloat = 12
    static let slotWidth: CGFloat = PanelLayout.cardWidth + 4
    static let stride: CGFloat = slotWidth + spacing

    static func range(offset: CGFloat, viewport: CGFloat, count: Int) -> Range<Int> {
        guard count > 0, viewport > 0, viewport.isFinite, offset.isFinite else { return 0..<0 }
        let content = max(0, CGFloat(count) * stride - spacing)
        let clampedOffset = min(max(0, offset), max(0, content - viewport))
        let firstVisible = max(0, Int(floor(clampedOffset / stride)))
        let visibleEnd = min(count, Int(ceil((clampedOffset + viewport) / stride)))
        let capacity = min(count, max(Int(ceil(viewport * 1.5 / stride)), visibleEnd - firstVisible))
        let preferredStart = Int(floor((clampedOffset - viewport * 0.25) / stride))
        let start = min(max(0, max(preferredStart, visibleEnd - capacity)), count - capacity)
        return start..<(start + capacity)
    }
}

/// Eager lightweight slots keep scroll geometry and offscreen scrollTo IDs stable.
/// Only active slots instantiate their content. Unlike a lazy stack, previously visited
/// card subtrees are removed explicitly, including their images, tasks and timeline views.
struct WindowedCardSlot<Content: View>: View {
    let active: Bool
    let height: CGFloat
    @ViewBuilder var content: () -> Content

    var body: some View {
        Group {
            if active { content() }
            else { Color.clear.accessibilityHidden(true).allowsHitTesting(false) }
        }
        .frame(width: CardRenderWindow.slotWidth, height: height)
        .transaction { transaction in
            // Window eviction must not retain outgoing card trees for an animation.
            transaction.animation = nil
        }
    }
}
