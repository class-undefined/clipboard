import AppKit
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

/// 面板里的推荐卡片。视觉上与 `ClipCard` 同级，但带推荐标记且默认掩码。
struct SuggestionCard: View {
    let suggestion: JevSuggestion
    let clip: Clip
    let selected: Bool
    var height: CGFloat = PanelLayout.cardHeight
    var use: () -> Void
    var dismiss: () -> Void
    @State private var revealed = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.demoReducedEffects) private var demoReducedEffects
    @Environment(\.colorSchemeContrast) private var contrast
    private var reduceMotion: Bool { systemReduceMotion || demoReducedEffects }

    var body: some View {
        VStack(spacing: 0) {
            header
            MaskedPreview(clip: clip, level: suggestion.sensitivity)
                .padding(.horizontal, 15).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: max(0, height - 94), alignment: .topLeading).clipped()
            footer
        }
        .frame(width: PanelLayout.cardWidth, height: height)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.separator.opacity(contrast == .increased ? 1 : 0.5), lineWidth: 0.5)
                .opacity(selected ? 0 : 1)
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.accent, lineWidth: 2)
                .padding(-2).opacity(selected ? 1 : 0)
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Jev 推荐，\(suggestion.kind.label)，来自\(suggestion.source)，\(suggestion.title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "sparkles").font(.system(size: 15, weight: .medium))
                .frame(width: 31, height: 31)
                .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 4) {
                Text("Jev 推荐").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Label("\(suggestion.source) · \(suggestion.kind.label)", systemImage: suggestion.kind.symbol)
                    .font(.system(size: 10)).opacity(0.85).lineLimit(1)
            }
            Spacer()
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    .opacity(0.8).frame(width: 28, height: 30)
            }.help("忽略这条推荐").accessibilityLabel("忽略推荐")
        }
        .foregroundStyle(Theme.headerInk).padding(.horizontal, 15).frame(height: 60)
        .background(LinearGradient(colors: [Theme.color(suggestion.kind), Theme.color(suggestion.kind).opacity(0.88)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private var footer: some View {
        HStack(spacing: 5) {
            Text("置信度 \(Int((suggestion.confidence * 100).rounded()))%").monospacedDigit()
            if suggestion.sensitivity.needsMasking {
                Text("·").padding(.horizontal, 1)
                Text(suggestion.sensitivity.label)
            }
            Spacer()
            if suggestion.sensitivity.needsMasking {
                Button {
                    // 按住显示原文，松手恢复。
                } label: {
                    Image(systemName: revealed ? "eye" : "eye.slash").font(.system(size: 11))
                }
                .onLongPressGesture(minimumDuration: 0.15, pressing: { pressing in revealed = pressing }, perform: {})
                .help("按住显示原文")
                .accessibilityLabel("按住显示原文")
            }
            Text("↵").font(.system(size: 10, weight: .medium))
        }
        .font(.system(size: 10)).foregroundStyle(Theme.muted).padding(.horizontal, 14).frame(height: 34)
    }
}

/// 菜单栏图标下的推荐浮窗。
struct SuggestionView: View {
    let suggestion: JevSuggestion
    let clip: Clip
    var targetApp: String
    var use: () -> Void
    var dismiss: () -> Void
    var retry: () -> Void
    var openPanel: () -> Void
    var hoverChanged: (Bool) -> Void
    @State private var revealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(Theme.accent)
                Text("Jev 推荐").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted).help("忽略")
            }
            .padding(.horizontal, 14).padding(.top, 13)

            Text("准备粘贴到 \(targetApp)")
                .font(.system(size: 11)).foregroundStyle(Theme.muted)
                .padding(.horizontal, 14).padding(.top, 3)

            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Label(suggestion.kind.label, systemImage: suggestion.kind.symbol).font(.system(size: 10))
                    Text("来自 \(suggestion.source)").font(.system(size: 10))
                    Spacer()
                    Text("置信度 \(Int((suggestion.confidence * 100).rounded()))%")
                        .font(.system(size: 10)).monospacedDigit()
                }.foregroundStyle(Theme.muted)

                MaskedPreview(clip: clip, level: suggestion.sensitivity, textLimit: 400)
                    .frame(maxWidth: .infinity, maxHeight: 150, alignment: .topLeading)

                if suggestion.sensitivity.needsMasking {
                    HStack(spacing: 5) {
                        Image(systemName: "eye.slash").font(.system(size: 10))
                        Text("已按「\(suggestion.sensitivity.label)」掩码，粘贴的仍是原文")
                            .font(.system(size: 10))
                        Spacer()
                        Text("按住下方按钮看原文").font(.system(size: 10))
                    }.foregroundStyle(Theme.muted)
                }
            }
            .padding(12)
            .background(Theme.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
            .padding(.horizontal, 14).padding(.top, 9)

            HStack(spacing: 8) {
                if suggestion.sensitivity.needsMasking {
                    Button {
                    } label: { Image(systemName: revealed ? "eye" : "eye.slash") }
                        .buttonStyle(.plain).foregroundStyle(Theme.muted)
                        .onLongPressGesture(minimumDuration: 0.15, pressing: { pressing in revealed = pressing }, perform: {})
                        .help("按住显示原文")
                }
                Spacer()
                Button("历史") { openPanel() }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Theme.muted)
                Button("重问") { retry() }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Theme.muted)
                Button("粘贴") { use() }.buttonStyle(.borderedProminent).controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
        }
        .frame(width: 320)
        .foregroundStyle(Theme.ink)
        .onHover(perform: hoverChanged)
    }
}

/// 浮窗生命周期与自动收起。
@MainActor
final class SuggestionPopoverController {
    private var popover: NSPopover?
    private var dismissTask: Task<Void, Never>?
    private let store: ClipboardStore
    var onPaste: ((Clip) -> Void)?
    var onOpenPanel: () -> Void = {}

    init(store: ClipboardStore) {
        self.store = store
    }

    var isShown: Bool { popover?.isShown == true }

    func show(relativeTo button: NSStatusBarButton, targetApp: String, retry: @escaping () -> Void) {
        guard let suggestion = store.suggestion, let clip = store.suggestionClip else { return }
        let controller = NSHostingController(rootView: SuggestionView(
            suggestion: suggestion,
            clip: clip,
            targetApp: targetApp,
            use: { [weak self] in
                guard let clip = self?.store.suggestionClip else { return }
                self?.close()
                self?.onPaste?(clip)
            },
            dismiss: { [weak self] in
                self?.close()
                self?.store.dismissSuggestion()
            },
            retry: { [weak self] in
                self?.close()
                retry()
            },
            openPanel: { [weak self] in
                self?.close()
                self?.onOpenPanel()
            },
            hoverChanged: { [weak self] hovering in
                hovering ? self?.cancelAutoDismiss() : self?.scheduleAutoDismiss()
            }))
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = controller
        self.popover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        scheduleAutoDismiss()
    }

    func close() {
        dismissTask?.cancel()
        dismissTask = nil
        popover?.performClose(nil)
        popover = nil
    }

    private func cancelAutoDismiss() {
        dismissTask?.cancel()
        dismissTask = nil
    }

    private func scheduleAutoDismiss() {
        cancelAutoDismiss()
        let seconds = max(3, store.jevPopoverSeconds)
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.close()
        }
    }
}
