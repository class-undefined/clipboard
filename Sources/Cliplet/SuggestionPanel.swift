import AppKit
import Combine
import SwiftUI

/// 掩码后的预览。按住「看原文」临时显示，松手恢复——只影响展示，不影响粘贴内容。
struct MaskedPreview: View {
    let clip: Clip
    let level: MaskLevel
    var textLimit = 1600
    @State private var revealed = false
    @State private var maskedImage: NSImage?

    private var isMasked: Bool { level.needsMasking }

    var body: some View {
        content
            .task(id: MaskKey(clip: clip.id, level: level)) {
                guard level.needsMasking, clip.kind == .image || clip.kind == .file else { maskedImage = nil; return }
                let source = clip.image
                maskedImage = await Task.detached(priority: .userInitiated) {
                    source.flatMap { JevMasking.maskImage($0, level: level) }
                }.value
            }
    }

    private struct MaskKey: Equatable {
        let clip: UUID
        let level: MaskLevel
    }

    @ViewBuilder private var content: some View {
        switch clip.kind {
        case .image:
            if let image = revealed ? clip.image : maskedImage {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.panel)
            } else {
                Label(isMasked ? "图片已掩码" : "图片无法预览", systemImage: isMasked ? "eye.slash" : "photo")
                    .font(.system(size: 11)).foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.panel)
            }
        case .file:
            VStack(alignment: .leading, spacing: 8) {
                if let image = revealed ? clip.image : maskedImage {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 90)
                }
                Text(fileListText).font(.system(size: 11)).lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .link:
            Text(JevMasking.maskLink(clip.text, level: revealed ? .public : level))
                .font(.system(size: 11)).lineLimit(4).textSelection(.enabled)
        case .code:
            Text(String(JevMasking.maskText(clip.text, level: revealed ? .public : level).prefix(1200)))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .lineSpacing(5).foregroundStyle(Theme.codeInk)
        case .text, .color:
            Text(String(JevMasking.maskText(clip.text, level: revealed ? .public : level).prefix(textLimit)))
                .font(.system(size: 12)).lineSpacing(7).foregroundStyle(Theme.ink.opacity(0.83))
        }
    }

    private var fileListText: String {
        let names = clip.fileURLs.map { revealed ? $0.lastPathComponent : JevMasking.maskFileName($0.lastPathComponent, level: level) }
        var lines = names.prefix(3).joined(separator: "\n")
        if clip.fileCount > 3 { lines += "\n以及另外 \(clip.fileCount - 3) 个文件" }
        return lines
    }
}

/// 浮窗的定位与尺寸。做成纯函数是为了能在测试里覆盖屏幕四边，
/// 不用真的把窗口开出来。
enum SuggestionPanelLayout {
    static let width: CGFloat = 344
    /// 指针与浮窗边缘的距离。
    static let cursorGap: CGFloat = 14
    /// 浮窗与屏幕边缘的最小距离。
    static let screenMargin: CGFloat = 10

    static let headerHeight: CGFloat = 46
    static let footerHeight: CGFloat = 44
    static let topRowHeight: CGFloat = 26
    static let previewHeight: CGFloat = 140
    static let maskNoteHeight: CGFloat = 18
    static let alternativesTitleHeight: CGFloat = 24
    static let alternativeRowHeight: CGFloat = 34
    static let runningHeight: CGFloat = 108
    static let declinedHeight: CGFloat = 168
    /// 备选最多列出几条，再多也没人看。
    static let maxAlternatives = 4

    /// 默认落在指针右下方；右边或下边放不下就翻到左/上，最后钳进可视区域。
    static func frame(size: NSSize, mouse: NSPoint, visible: NSRect) -> NSRect {
        var x = mouse.x + cursorGap
        if x + size.width > visible.maxX - screenMargin {
            x = mouse.x - cursorGap - size.width
        }
        var y = mouse.y - cursorGap - size.height
        if y < visible.minY + screenMargin {
            y = mouse.y + cursorGap
        }
        let minX = visible.minX + screenMargin
        let minY = visible.minY + screenMargin
        x = min(max(x, minX), max(minX, visible.maxX - screenMargin - size.width))
        y = min(max(y, minY), max(minY, visible.maxY - screenMargin - size.height))
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    /// 高度只由状态决定，不做测量——测量会在内容切换时让窗口跳一下。
    static func height(outcome: JevOutcome?, alternatives: Int, masked: Bool) -> CGFloat {
        switch outcome {
        case .running, .none:
            return runningHeight
        case .declined:
            return declinedHeight
        case .suggested:
            var value = headerHeight + topRowHeight + previewHeight + 14 + footerHeight
            if masked { value += maskNoteHeight }
            if alternatives > 0 {
                value += alternativesTitleHeight
                    + CGFloat(min(alternatives, maxAlternatives)) * alternativeRowHeight
            }
            return value
        }
    }

    static func size(outcome: JevOutcome?, alternatives: Int, masked: Bool) -> NSSize {
        NSSize(width: width, height: height(outcome: outcome, alternatives: alternatives, masked: masked))
    }
}

/// 浮窗的显示状态。放在模型里而不是视图的 `@State`，是因为键盘监听在控制器上，
/// 它要能改选中项、也要能读回选中项。
@MainActor
final class SuggestionPanelModel: ObservableObject {
    @Published var outcome: JevOutcome?
    @Published var choices: [JevChoice] = []
    @Published var selection = 0
    @Published var targetApp = ""
    /// 直接粘贴没成时的兜底文案。留在面板里显示，而不是关掉面板让用户以为没反应。
    @Published var notice: String?

    var selected: JevChoice? { choices.indices.contains(selection) ? choices[selection] : nil }
    var alternatives: [JevChoice] { Array(choices.dropFirst().prefix(SuggestionPanelLayout.maxAlternatives)) }
}

struct SuggestionPanelView: View {
    @ObservedObject var model: SuggestionPanelModel
    var use: (JevChoice) -> Void
    var retry: () -> Void
    var dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.demoReducedEffects) private var demoReducedEffects
    @Environment(\.colorSchemeContrast) private var contrast
    private var reduceMotion: Bool { systemReduceMotion || demoReducedEffects }

    private var masked: Bool {
        if case .suggested(let suggestion) = model.outcome { return suggestion.sensitivity.needsMasking }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            footer
        }
        .frame(width: SuggestionPanelLayout.width,
               height: SuggestionPanelLayout.height(outcome: model.outcome,
                                                    alternatives: model.alternatives.count,
                                                    masked: masked))
        .background(Theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.separator.opacity(contrast == .increased ? 1 : 0.6), lineWidth: 0.5)
        }
        .foregroundStyle(Theme.ink)
    }

    // MARK: - 头部

    private var subtitle: String {
        switch model.outcome {
        case .running: return "正在推断…"
        case .declined: return "没有可推荐的内容"
        case .suggested(let suggestion):
            let app = suggestion.targetApp.isEmpty ? model.targetApp : suggestion.targetApp
            let percent = Int((suggestion.confidence * 100).rounded())
            return app.isEmpty ? "置信度 \(percent)%" : "准备粘贴到 \(app) · 置信度 \(percent)%"
        case .none: return ""
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "sparkles").font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Jev 推荐").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(subtitle).font(.system(size: 10)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer()
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.muted).frame(width: 26, height: 28)
            }
            .buttonStyle(.plain)
            .help("忽略这条推荐").accessibilityLabel("忽略推荐")
        }
        .padding(.horizontal, 14).frame(height: SuggestionPanelLayout.headerHeight)
        .overlay(alignment: .bottom) { Divider() }
    }

    // MARK: - 内容

    @ViewBuilder private var content: some View {
        switch model.outcome {
        case .running:
            HStack(spacing: 9) {
                ProgressView().controlSize(.small)
                Text("Jev 正在推断…").font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .declined(let reason):
            VStack(spacing: 10) {
                Image(systemName: "sparkles").font(.system(size: 22, weight: .light))
                    .foregroundStyle(Theme.accent.opacity(0.75))
                Text(reason).font(.system(size: 12)).multilineTextAlignment(.center)
                    .foregroundStyle(Theme.ink.opacity(0.85)).lineLimit(3)
                    .padding(.horizontal, 18)
                Button("重问") { retry() }.controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .suggested(let suggestion):
            VStack(spacing: 0) {
                if let top = model.choices.first {
                    topPick(top, suggestion: suggestion)
                }
                if !model.alternatives.isEmpty {
                    alternativesList
                }
            }
        case .none:
            EmptyView()
        }
    }

    private func topPick(_ choice: JevChoice, suggestion: JevSuggestion) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Label(choice.clip.kind.label, systemImage: choice.clip.kind.symbol).font(.system(size: 10))
                Text("来自 \(choice.clip.source)").font(.system(size: 10))
                Spacer()
                Text(percent(choice.probability)).font(.system(size: 10)).monospacedDigit()
            }
            .foregroundStyle(Theme.muted)
            .frame(height: SuggestionPanelLayout.topRowHeight)

            MaskedPreview(clip: choice.clip, level: choice.level, textLimit: 600)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: SuggestionPanelLayout.previewHeight, alignment: .topLeading)
                .clipped()
                .background(Theme.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))

            if suggestion.sensitivity.needsMasking {
                HStack(spacing: 5) {
                    Image(systemName: "eye.slash").font(.system(size: 10))
                    Text("已按「\(suggestion.sensitivity.label)」掩码，粘贴的仍是原文")
                        .font(.system(size: 10))
                    Spacer()
                }
                .foregroundStyle(Theme.muted)
                .frame(height: SuggestionPanelLayout.maskNoteHeight)
            }
        }
        .padding(.horizontal, 14).padding(.top, 10)
        .background(model.selection == 0 ? Theme.accent.opacity(0.10) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { model.selection = 0 }
        .onTapGesture(count: 2) { use(choice) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("首选，\(choice.clip.kind.label)，来自 \(choice.clip.source)，\(choice.clip.title)")
    }

    private var alternativesList: some View {
        VStack(spacing: 0) {
            Text("其他候选").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: SuggestionPanelLayout.alternativesTitleHeight)
            ForEach(Array(model.alternatives.enumerated()), id: \.element.id) { index, choice in
                // 序号承接首选：首选是 1，备选从 2 起。
                alternativeRow(choice, number: index + 2, selected: model.selection == index + 1)
            }
        }
        .padding(.horizontal, 14).padding(.top, 8)
    }

    private func alternativeRow(_ choice: JevChoice, number: Int, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Text("\(number)").font(.system(size: 10, weight: .medium)).monospacedDigit()
                .frame(width: 14, alignment: .leading)
            Image(systemName: choice.clip.kind.symbol).font(.system(size: 10))
                .frame(width: 14)
            Text(choice.clip.title).font(.system(size: 11)).lineLimit(1)
            Text(choice.clip.source).font(.system(size: 10)).foregroundStyle(Theme.muted).lineLimit(1)
            Spacer()
            Text(percent(choice.probability)).font(.system(size: 10)).monospacedDigit()
                .foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 8)
        .frame(height: SuggestionPanelLayout.alternativeRowHeight)
        .background(selected ? Theme.accent.opacity(0.14) : .clear,
                    in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .onTapGesture { model.selection = number - 1 }
        .onTapGesture(count: 2) { use(choice) }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: selected)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("候选 \(number)，\(choice.clip.kind.label)，来自 \(choice.clip.source)，\(choice.clip.title)，概率 \(percent(choice.probability))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 底栏

    private var footer: some View {
        HStack(spacing: 8) {
            if let notice = model.notice {
                Image(systemName: "exclamationmark.circle").font(.system(size: 10))
                Text(notice).lineLimit(2).foregroundStyle(Theme.ink)
            } else {
                Keycap(text: "↑↓"); Text("选择")
                Keycap(text: "↵"); Text("粘贴")
                Keycap(text: "esc"); Text("收起")
                Spacer()
                Button("重问") { retry() }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.muted)
            }
        }
        .font(.system(size: 10)).foregroundStyle(Theme.muted)
        .padding(.horizontal, 14).frame(height: SuggestionPanelLayout.footerHeight)
        .overlay(alignment: .top) { Divider() }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: model.notice)
    }

    private func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }
}

/// 指针旁的推荐浮窗。不是菜单栏图标下的 popover，也不在主面板里。
@MainActor
final class SuggestionPanelController: NSObject, NSWindowDelegate {
    private let store: ClipboardStore
    private let model = SuggestionPanelModel()
    private var panel: NSPanel?
    private var monitor: Any?
    private var observers: [AnyCancellable] = []
    /// 打开时的指针位置。内容变化时按它重新定位，而不是跟着当前指针跑。
    private var anchor = NSPoint.zero
    /// 取用某一项。返回非 nil 表示直接粘贴没发生，把文案留在面板里。
    var paste: (Clip) -> String? = { _ in nil }
    var retry: () -> Void = {}

    init(store: ClipboardStore) {
        self.store = store
        super.init()
        observers.append(store.didChangeJevState.sink { [weak self] in self?.refresh() })
    }

    var isShown: Bool { panel?.isVisible == true }
    /// `--snapshot` 留档用：抓到的是浮窗内容而不是主面板。
    var contentView: NSView? { panel?.contentView }

    /// 打开浮窗。无论有没有推荐，都会显示一种终态——按下快捷键却什么都没出现是最难排查的失败。
    func show(mouse: NSPoint) {
        model.notice = nil
        model.selection = 0
        anchor = mouse
        refresh()
        let panel = self.panel ?? makePanel()
        self.panel = panel
        resize()
        panel.makeKeyAndOrderFront(nil)
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.panel?.isKeyWindow == true else { return event }
                return self.handle(event)
            }
        }
    }

    func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        panel?.orderOut(nil)
    }

    /// 内容变了就跟着变：请求开始时是加载态，结束时换成结果或原因。
    func refresh() {
        let previous = model.outcome
        model.outcome = store.jevOutcome
        model.choices = store.jevChoices
        model.targetApp = store.suggestion?.targetApp ?? ""
        if model.selection >= model.choices.count { model.selection = 0 }
        guard previous != model.outcome else { return }
        model.notice = nil
        guard isShown else { return }
        resize()
    }

    // MARK: - 内部

    private func makePanel() -> NSPanel {
        let panel = ClipboardPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        panel.title = "Jev 推荐"
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
        panel.delegate = self
        let hosting = NSHostingView(rootView: SuggestionPanelView(
            model: model,
            use: { [weak self] choice in self?.use(choice) },
            retry: { [weak self] in self?.retry() },
            dismiss: { [weak self] in
                self?.close()
                self?.store.dismissSuggestion()
            })
            .environment(\.demoReducedEffects, store.demo && CommandLine.arguments.contains("--demo-reduced-effects")))
        panel.contentView = hosting
        return panel
    }

    /// 尺寸随状态变，位置也要跟着重算：面板变高后原来的原点可能把它顶出屏幕。
    /// 窗口还没显示时也照样设原点，否则第一次弹出会落在 (0,0)。
    private func resize() {
        guard let panel else { return }
        let size = SuggestionPanelLayout.size(outcome: model.outcome,
                                              alternatives: model.alternatives.count,
                                              masked: masked)
        panel.setContentSize(size)
        let visible = panel.screen?.visibleFrame ?? screen(containing: anchor)
        panel.setFrameOrigin(SuggestionPanelLayout.frame(size: size, mouse: anchor, visible: visible).origin)
    }

    private var masked: Bool {
        if case .suggested(let suggestion) = model.outcome { return suggestion.sensitivity.needsMasking }
        return false
    }

    private func use(_ choice: JevChoice) {
        guard let clip = store.fullClip(choice.clip) else {
            model.notice = "内容已不在历史里"
            return
        }
        if let notice = paste(clip) {
            model.notice = notice
        } else {
            close()
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 { close(); return nil }  // esc
        guard !model.choices.isEmpty, flags.isEmpty || flags == .shift else { return event }
        if event.keyCode == 126 { move(-1); return nil }  // ↑
        if event.keyCode == 125 { move(1); return nil }   // ↓
        if event.keyCode == 36 || event.keyCode == 76 {   // ↵ / 小键盘 ↵
            guard let selected = model.selected else { return nil }
            use(selected)
            return nil
        }
        return event
    }

    /// 选中项只在看得见的范围内移动：列表最多列 `maxAlternatives` 条。
    private func move(_ delta: Int) {
        let count = min(model.choices.count, 1 + SuggestionPanelLayout.maxAlternatives)
        guard count > 0 else { return }
        model.selection = max(0, min(count - 1, model.selection + delta))
    }

    /// 屏幕正在重配（合盖、拔掉外接屏）时 `NSScreen.main` 可能是 nil，
    /// 而 `resize()` 现在无论窗口可不可见都会走到这里，所以不能强解包。
    /// 没有任何屏幕时退回一个零矩形，落点计算会把它钳到原点——难看但不会崩。
    private func screen(containing point: NSPoint) -> NSRect {
        if let match = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) {
            return match.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? .zero
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}
