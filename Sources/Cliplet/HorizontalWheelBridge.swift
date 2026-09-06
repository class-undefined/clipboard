import AppKit
import SwiftUI

struct HorizontalWheelBridge: NSViewRepresentable {
    var feedback: CardScrollFeedback
    func makeNSView(context: Context) -> WheelView {
        let view = WheelView()
        view.feedback = feedback
        return view
    }
    func updateNSView(_ nsView: WheelView, context: Context) {
        nsView.feedback = feedback
    }
    static func dismantleNSView(_ nsView: WheelView, coordinator: ()) { nsView.stop() }

    final class WheelView: NSView {
        private var monitor: Any?
        private var boundsObserver: NSObjectProtocol?
        weak var feedback: CardScrollFeedback?
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            DispatchQueue.main.async { [weak self] in self?.observeScroll() }
        }
        private func observeScroll() {
            guard boundsObserver == nil, let scroll = enclosingScrollView else { return }
            scroll.contentView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateFeedback() }
            }
            feedback?.seek = { [weak scroll] fraction in
                guard let scroll, let document = scroll.documentView else { return }
                let viewport = scroll.contentView
                viewport.scroll(to: NSPoint(x: max(0, document.frame.width - viewport.bounds.width) * fraction, y: viewport.bounds.minY))
                scroll.reflectScrolledClipView(viewport)
            }
            updateFeedback()
        }
        private func updateFeedback() {
            guard let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            feedback?.update(offset: scroll.contentView.bounds.minX, viewport: scroll.contentView.bounds.width, content: document.frame.width)
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.observeScroll() }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let scroll = self.enclosingScrollView, let window = self.window,
                      event.window === window,
                      scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil)),
                      abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
                      let document = scroll.documentView else { return event }
                let viewport = scroll.contentView
                let limit = max(0, document.frame.width - viewport.bounds.width)
                guard limit > 0 else { return event }
                let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 24)
                let x = Self.offset(current: viewport.bounds.minX, delta: delta, limit: limit)
                viewport.scroll(to: NSPoint(x: x, y: viewport.bounds.minY))
                scroll.reflectScrolledClipView(viewport)
                return nil
            }
        }
        static func offset(current: CGFloat, delta: CGFloat, limit: CGFloat) -> CGFloat {
            min(max(0, current - delta), max(0, limit))
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            boundsObserver = nil
            feedback?.seek = nil
        }
        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        }
    }
}

@MainActor
final class CardScrollFeedback: ObservableObject {
    @Published private(set) var offset: CGFloat = 0
    @Published var visible = false
    @Published var fraction: CGFloat = 0
    @Published var proportion: CGFloat = 1
    var seek: ((CGFloat) -> Void)?
    private var hideTask: Task<Void, Never>?
    func update(offset: CGFloat, viewport: CGFloat, content: CGFloat) {
        if self.offset != offset { self.offset = offset }
        proportion = min(1, viewport / max(1, content))
        fraction = min(1, max(0, offset / max(1, content - viewport)))
        visible = proportion < 1
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            self?.visible = false
        }
    }
    deinit { hideTask?.cancel() }
}

struct CardScrollIndicator: View {
    @ObservedObject var feedback: CardScrollFeedback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.demoReducedEffects) private var demoReducedEffects
    @State private var dragStart: CGFloat?
    var body: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, max(32, geometry.size.width * feedback.proportion))
            let travel = max(1, geometry.size.width - width)
            Capsule().fill(Theme.muted.opacity(0.48))
                .frame(width: width, height: 3)
                .frame(height: 12).contentShape(Rectangle())
                .offset(x: travel * feedback.fraction)
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    if dragStart == nil { dragStart = feedback.fraction }
                    feedback.seek?(min(1, max(0, (dragStart ?? 0) + value.translation.width / travel)))
                }.onEnded { _ in dragStart = nil })
        }
        .opacity(feedback.visible || dragStart != nil ? 1 : 0)
        .animation(reduceMotion || demoReducedEffects ? nil : .easeInOut(duration: feedback.visible ? 0.14 : 0.28), value: feedback.visible)
        .allowsHitTesting(feedback.visible || dragStart != nil)
        .accessibilityLabel("卡片滚动位置")
        .accessibilityValue("\(Int(feedback.fraction * 100))%")
        .accessibilityAdjustableAction { direction in
            feedback.seek?(min(1, max(0, feedback.fraction + (direction == .increment ? 0.1 : -0.1))))
        }
    }
}
