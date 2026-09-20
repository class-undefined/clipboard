import SwiftUI
import AppKit
import ApplicationServices
import ServiceManagement

struct ClipboardView: View {
    @ObservedObject var store: ClipboardStore
    @ObservedObject private var permission = AccessibilityPermission.shared
    private var effectiveDirectPaste: Bool { store.directPaste && permission.isGranted }
    var useClip: (Clip, Bool) -> Void
    var dismiss: () -> Void
    var openSettings: () -> Void
    @FocusState private var searchFocused: Bool
    @State private var showBoard = false
    @State private var boardName = ""
    @State private var preview: Clip?
    @State private var lastHoverLocation = NSEvent.mouseLocation
    @StateObject private var scrollFeedback = CardScrollFeedback()
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.demoReducedEffects) private var demoReducedEffects
    @Environment(\.colorSchemeContrast) private var contrast
    private var reduceMotion: Bool { systemReduceMotion || demoReducedEffects }
    private var reduceTransparency: Bool { systemReduceTransparency || demoReducedEffects }

    private var panelShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20)
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                topbar(compact: false)
                topbar(compact: true)
            }
            Divider().padding(.horizontal, PanelLayout.inset)
            if store.filtered.isEmpty { emptyState } else { cards }
            footer
        }
        .background {
            ZStack {
                PanelMaterial(opaque: reduceTransparency)
                Theme.panel.opacity(reduceTransparency ? 1 : 0.12)
            }
        }
        .foregroundStyle(Theme.ink)
        .clipShape(panelShape)
        .overlay(panelShape.strokeBorder(Theme.separator.opacity(contrast == .increased ? 1 : 0.5), lineWidth: 0.5).allowsHitTesting(false))
        .buttonStyle(QuietButton())
        .onReceive(NotificationCenter.default.publisher(for: .focusClipSearch)) { _ in searchFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: .previewClip)) { _ in preview = store.selected }
        .onChange(of: store.query) { _, _ in store.selectedID = store.filtered.first?.id }
        .onChange(of: store.selection) { _, _ in store.selectedID = store.filtered.first?.id }
        .onChange(of: store.kindFilter) { _, _ in store.selectedID = store.filtered.first?.id }
        .sheet(item: $preview) { clip in
            if let full = store.fullClip(clip) { ClipDetail(clip: full, copy: { useClip(clip, false) }) }
        }
        .sheet(isPresented: $showBoard) { boardSheet }
    }

    private func topbar(compact: Bool) -> some View {
        GlassControls {
        HStack(spacing: 16) {
            HStack(spacing: 9) {
                Image(systemName: "square.on.square.fill").font(.system(size: 21, weight: .semibold)).foregroundStyle(Theme.accent)
                if !compact {
                    Text("cliplet").font(.system(size: 23, weight: .bold, design: .rounded)).tracking(-0.7)
                }
            }.fixedSize().padding(.trailing, compact ? 0 : 8)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    tab("剪切板历史", icon: "clock.arrow.circlepath", id: "history", color: Theme.accent)
                    tab("收藏", icon: "pin", id: "pinned", color: Theme.accent)
                    ForEach(store.boards) { board in
                        tab(board.name, icon: "circle.fill", id: board.id.uuidString, color: Theme.boardColors[board.colorIndex % 5])
                            .contextMenu { Button("删除分组（保留内容）", role: .destructive) { store.deleteBoard(board) } }
                    }
                    Button { showBoard = true } label: {
                        Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 34, height: 34)
                    }.help("新建分组")
                }
                .padding(.horizontal, 4).padding(.vertical, 6)
            }.frame(minWidth: compact ? 140 : 270)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(Theme.muted)
                TextField("搜索剪切板", text: $store.query).textFieldStyle(.plain).font(.system(size: 13)).focused($searchFocused)
                if !store.query.isEmpty {
                    Button { store.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted) }
                } else { Keycap(text: "⌘ F") }
            }
            .padding(.horizontal, 13).frame(width: compact ? 186 : 254, height: 36)
            .modifier(GlassControlSurface())
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(searchFocused ? Theme.accent.opacity(0.8) : .clear, lineWidth: 1.5).allowsHitTesting(false))
            typeFilter
            HStack(spacing: 8) {
                Button(action: openSettings) {
                    Image(systemName: "gearshape").font(.system(size: 15, weight: .medium)).frame(width: 36, height: 36)
                        .modifier(GlassControlSurface())
                }.help("设置").accessibilityLabel("设置")
                Button(action: dismiss) {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).frame(width: 36, height: 36)
                        .modifier(GlassControlSurface())
                }.help("收起 · Esc").accessibilityLabel("收起面板")
            }
        }
        .padding(.horizontal, PanelLayout.inset).frame(height: 70)
        }
    }
    private func tab(_ title: String, icon: String, id: String, color: Color) -> some View {
        Button {
            store.selection = id
            searchFocused = false
        } label: {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: icon == "circle.fill" ? 7 : 12, weight: .medium)).foregroundStyle(store.selection == id ? Theme.accent : color)
                Text(title).font(.system(size: 12, weight: store.selection == id ? .semibold : .medium)).fixedSize()
            }
            .foregroundStyle(store.selection == id ? Theme.ink : Theme.muted)
            .padding(.horizontal, 13).frame(height: 34)
            .modifier(GlassControlSurface(enabled: store.selection == id))
        }
        .accessibilityAddTraits(store.selection == id ? .isSelected : [])
    }
    private var typeFilter: some View {
            Menu {
                Button("全部类型") { store.kindFilter = nil }
                Divider()
                ForEach(ClipKind.allCases) { kind in
                    Button { store.kindFilter = kind } label: { Label(kind.label, systemImage: kind.symbol) }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal.decrease")
                    Text(store.kindFilter?.label ?? "全部类型")
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }.font(.system(size: 12)).foregroundStyle(Theme.ink)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                .padding(.horizontal, 14).frame(height: 32)
                .modifier(GlassControlSurface()).fixedSize()
    }
    private var cards: some View {
        GeometryReader { geometry in
        let list = store.cardStripClips
        let showsSuggestion = store.hasSuggestionSlot
        let height = min(PanelLayout.cardHeight, max(150, geometry.size.height - 30))
        let range = CardRenderWindow.range(offset: scrollFeedback.offset,
            viewport: max(0, geometry.size.width - 2 * (PanelLayout.inset - 2)), count: list.count + (showsSuggestion ? 1 : 0))
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: CardRenderWindow.spacing) {
                    if showsSuggestion, let suggestion = store.suggestion, let suggested = store.suggestionClip {
                        WindowedCardSlot(active: range.contains(0), height: height) {
                            SuggestionCard(suggestion: suggestion, clip: suggested,
                                           selected: store.suggestionFocused, height: height,
                                           use: { useClip(suggested, false) },
                                           dismiss: { store.dismissSuggestion() })
                                .padding(.horizontal, 2)
                                .onTapGesture(count: 2) { useClip(suggested, false) }
                                .onTapGesture { store.suggestionFocused = true; searchFocused = false }
                                .onHover { if $0 { selectHovered(suggestionSlot: true) } }
                                .onContinuousHover { phase in
                                    if case .active = phase { selectHovered(suggestionSlot: true) }
                                }
                        }.id(ClipboardStore.suggestionSlotID)
                    }
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, clip in
                        let stripIndex = index + (showsSuggestion ? 1 : 0)
                        WindowedCardSlot(active: range.contains(stripIndex), height: height) {
                            ClipCard(clip: clip, shortcutNumber: store.shortcutNumber(forStripIndex: stripIndex),
                                     selected: store.highlightedClipID == clip.id,
                                     height: height,
                                     pin: { store.pin(clip) })
                                .padding(.horizontal, 2)
                                .onTapGesture(count: 2) { useClip(clip, false) }
                                .onTapGesture { store.suggestionFocused = false; store.selectedID = clip.id; searchFocused = false }
                                .onHover { if $0 { selectHovered(clip.id) } }
                                .onContinuousHover { phase in
                                    if case .active = phase { selectHovered(clip.id) }
                                }
                                .contextMenu {
                                    Button("复制内容") { useClip(clip, false) }
                                    if !clip.text.isEmpty { Button("复制为纯文本") { useClip(clip, true) } }
                                    Button("预览") { preview = clip }
                                    Divider()
                                    Button(clip.isPinned ? "取消收藏" : "收藏") { store.pin(clip) }
                                    Menu("移到分组") {
                                        Button("不分组") { store.move(clip, to: nil) }
                                        ForEach(store.boards) { board in Button(board.name) { store.move(clip, to: board.id) } }
                                    }
                                    Divider()
                                    Button("删除", role: .destructive) { store.delete(clip) }
                                }
                        }.id(clip.id)
                    }
                }.padding(.top, 14).padding(.bottom, 16)
                    .background(HorizontalWheelBridge(feedback: scrollFeedback))
            }
            .overlay(alignment: .bottom) { CardScrollIndicator(feedback: scrollFeedback).frame(height: 12) }
            .padding(.horizontal, PanelLayout.inset - 2)
            .onChange(of: store.scrollToStartRequest) { _, _ in
                if let id = leadingSlotID { proxy.scrollTo(id, anchor: .leading) }
            }
            .onChange(of: store.selectionScrollRequest) { _, _ in
                if let id = store.focusedSlotID {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { proxy.scrollTo(id) }
                }
            }
            .onChange(of: store.query) { _, _ in
                if let id = leadingSlotID { proxy.scrollTo(id, anchor: .leading) }
            }
            .onChange(of: store.selection) { _, _ in
                if let id = leadingSlotID { proxy.scrollTo(id, anchor: .leading) }
            }
            .onChange(of: store.kindFilter) { _, _ in
                if let id = leadingSlotID { proxy.scrollTo(id, anchor: .leading) }
            }
        }
        }
    }
    /// 卡片带最前面的槽位，用于把视图滚回起点。
    private var leadingSlotID: UUID? {
        store.hasSuggestionSlot ? ClipboardStore.suggestionSlotID : store.cardStripClips.first?.id
    }
    private func selectHovered(_ id: UUID) {
        let location = NSEvent.mouseLocation
        // Scrolling under a stationary pointer must not steal keyboard selection.
        guard location != lastHoverLocation else { return }
        lastHoverLocation = location
        store.suggestionFocused = false
        store.selectedID = id
    }
    private func selectHovered(suggestionSlot: Bool) {
        let location = NSEvent.mouseLocation
        guard location != lastHoverLocation else { return }
        lastHoverLocation = location
        store.suggestionFocused = suggestionSlot
    }
    private var emptyState: some View {
        HStack(spacing: 34) {
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(Theme.accent.opacity(0.12)).frame(width: 110, height: 130).rotationEffect(.degrees(-13)).offset(x: -12)
                RoundedRectangle(cornerRadius: 14).fill(Theme.card).frame(width: 110, height: 130).rotationEffect(.degrees(8)).shadow(color: .black.opacity(0.05), radius: 10, y: 4)
                Image(systemName: store.query.isEmpty ? "doc.on.clipboard" : "magnifyingglass").font(.system(size: 35, weight: .light)).foregroundStyle(Theme.accent)
            }
            VStack(alignment: .leading, spacing: 12) {
                Text(store.query.isEmpty && store.kindFilter == nil ? (store.selection == "history" ? "从一次 ⌘C 开始。" : "把值得留下的，放在这里。") : "暂时没有找到内容").font(.system(size: 22, weight: .medium))
                Text(store.query.isEmpty && store.kindFilter == nil ? (store.selection == "history" ? "复制文本、链接或图片，Cliplet 会为你记住。\n按 \(store.hotKey.display)，随时唤回你的灵感。" : "在历史卡片上右键，收藏或移到这个分组。") : "试试其他关键词，或清除类型筛选。")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted).lineSpacing(6)
                if !store.query.isEmpty || store.kindFilter != nil {
                    Button("清除筛选") { store.query = ""; store.kindFilter = nil }.foregroundStyle(Theme.accent)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var footer: some View {
        HStack(spacing: 8) {
            Text("\(store.demo ? store.filtered.count : store.totalCount) 条内容").monospacedDigit()
            if !store.demo && (store.hasPreviousPage || store.hasNextPage) {
                Button { store.previousPage() } label: { Image(systemName: "chevron.left") }
                    .disabled(!store.hasPreviousPage).help("上一页")
                Text("\(store.pageOffset / ClipboardStore.pageSize + 1) / \((store.totalCount + ClipboardStore.pageSize - 1) / ClipboardStore.pageSize)").monospacedDigit()
                Button { store.nextPage() } label: { Image(systemName: "chevron.right") }
                    .disabled(!store.hasNextPage).help("下一页")
            }
            Text("·")
            Button { store.paused.toggle() } label: {
                HStack(spacing: 6) {
                    Circle().fill(store.paused ? Color.orange : Color(hex: "88AC97")).frame(width: 5, height: 5)
                    Text(store.demo ? "示例内容 · 不记录剪切板" : (store.paused ? "已暂停记录" : "正在记录"))
                }
            }.help(store.paused ? "点击继续记录" : "点击暂停记录").disabled(store.demo)
            Text("·").padding(.horizontal, 3)
            Image(systemName: "internaldrive").font(.system(size: 10))
            Text("仅保存在本机")
            Spacer()
            if let error = store.storageError {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(error).lineLimit(1).help(error)
            } else if let toast = store.toast {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(hex: "78A28B"))
                Text(toast).foregroundStyle(Theme.ink).lineLimit(1).help(toast)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Keycap(text: "← →"); Text("选择").padding(.trailing, 8)
                        Keycap(text: "空格"); Text("预览").padding(.trailing, 8)
                        Keycap(text: "↵"); Text(effectiveDirectPaste ? "粘贴" : "复制").padding(.trailing, 8)
                        Keycap(text: "⌘ 1–9"); Text("快速取用")
                    }.fixedSize()
                    HStack(spacing: 8) { Keycap(text: "↵"); Text(effectiveDirectPaste ? "粘贴" : "复制"); Keycap(text: "Esc"); Text("收起") }.fixedSize()
                }
            }
        }.font(.system(size: 11)).foregroundStyle(Theme.muted)
            .padding(.horizontal, PanelLayout.inset).frame(height: 42)
            .overlay(alignment: .top) { Divider().padding(.horizontal, PanelLayout.inset) }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: store.toast)
    }

    private var boardSheet: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label("给灵感一个位置", systemImage: "folder.badge.plus").font(.title2.weight(.semibold))
            TextField("分组名称", text: $boardName).textFieldStyle(.roundedBorder).onSubmit { createBoard() }
            HStack {
                Button("取消") { showBoard = false }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("创建分组", action: createBoard).keyboardShortcut(.defaultAction)
                    .disabled(boardName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(28).frame(width: 350)
    }
    private func createBoard() {
        guard !boardName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.addBoard(boardName); boardName = ""; showBoard = false
    }
}

struct ClipCard: View {
    let clip: Clip
    /// 底部显示的 ⌘n 序号；推荐槽位占位后由 `shortcutNumber(forStripIndex:)` 给出。
    let shortcutNumber: Int?
    let selected: Bool
    var height: CGFloat = PanelLayout.cardHeight
    var pin: () -> Void
    @State private var thumbnail: NSImage?
    @State private var appIcon: NSImage?
    @State private var fileIcon: NSImage?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.demoReducedEffects) private var demoReducedEffects
    @Environment(\.colorSchemeContrast) private var contrast
    private var reduceMotion: Bool { systemReduceMotion || demoReducedEffects }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                sourceIcon
                VStack(alignment: .leading, spacing: 4) {
                    Text(clip.source).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Label(clip.kind.label, systemImage: clip.kind.symbol).font(.system(size: 10)).opacity(0.85)
                }
                Spacer()
                Button(action: pin) {
                    Image(systemName: clip.isPinned ? "pin.fill" : "pin").font(.system(size: 12))
                        .opacity(clip.isPinned || selected ? 1 : 0.65).frame(width: 28, height: 30)
                }.help(clip.isPinned ? "取消收藏" : "收藏").accessibilityLabel(clip.isPinned ? "取消收藏" : "收藏")
            }.foregroundStyle(Theme.headerInk).padding(.horizontal, 15).frame(height: 60)
                .background(LinearGradient(colors: [Theme.color(clip.kind), Theme.color(clip.kind).opacity(0.88)], startPoint: .topLeading, endPoint: .bottomTrailing))
            content.frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: max(0, height - 94), alignment: .topLeading).clipped()
            HStack(spacing: 5) {
                TimelineView(.periodic(from: clip.createdAt, by: 60)) { _ in
                    Text(clip.createdAt.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))
                        .lineLimit(1).help(clip.createdAt.formatted())
                }
                Spacer()
                if clip.kind == .text || clip.kind == .code { Text("\(clip.text.count) 字符") }
                else { Text(clip.kind == .file ? "\(clip.fileCount) 个文件" : clip.kind.label) }
                if let shortcutNumber {
                    Text("⌘\(shortcutNumber)").font(.system(size: 10, weight: .medium)).padding(.leading, 6)
                }
            }.font(.system(size: 10)).foregroundStyle(Theme.muted).padding(.horizontal, 14).frame(height: 34)
        }
        .frame(width: PanelLayout.cardWidth, height: height)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.separator.opacity(contrast == .increased ? 1 : 0.5), lineWidth: 0.5)
                .opacity(selected ? 0 : 1)
            // The ring's inner edge coincides with the card's outer edge.
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.accent, lineWidth: 2)
                .padding(-2).opacity(selected ? 1 : 0)
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(clip.kind.label)，\(clip.source)，\(clip.title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .task(id: clip) { thumbnail = clip.image }
        .task(id: clip.bundleID) {
            appIcon = clip.bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
                .map { NSWorkspace.shared.icon(forFile: $0.path) }
        }
        .task(id: clip.fileURLs.first) {
            fileIcon = clip.fileURLs.first.map { NSWorkspace.shared.icon(forFile: $0.path) }
        }
    }
    private var sourceIcon: some View {
        Group {
            if let appIcon {
                Image(nsImage: appIcon).resizable().interpolation(.high)
            } else {
                Image(systemName: clip.kind.symbol).font(.system(size: 15, weight: .medium)).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 7))
            }
        }.frame(width: 31, height: 31)
    }
    @ViewBuilder private var content: some View {
        switch clip.kind {
        case .color:
            ZStack {
                Color(hex: clip.text)
                VStack(alignment: .leading, spacing: 6) {
                    Spacer()
                    Text(clip.text.uppercased()).font(.system(size: 29, weight: .light, design: .monospaced)).tracking(-1)
                    Text("HEX COLOR").font(.system(size: 8, weight: .semibold)).tracking(2)
                }.foregroundStyle(colorForeground).frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
        case .link:
            VStack(alignment: .leading, spacing: 13) {
                HStack { Image(systemName: "globe").font(.system(size: 26, weight: .ultraLight)); Spacer(); Image(systemName: "arrow.up.right").font(.system(size: 14)) }
                    .foregroundStyle(Theme.color(.link)).padding(.bottom, 4)
                Text(clip.title).font(.system(size: 18, weight: .semibold)).tracking(-0.5).lineLimit(2)
                Text(clip.text).font(.system(size: 10)).foregroundStyle(Theme.muted).lineLimit(3).lineSpacing(3)
            }.padding(18)
        case .image:
            if let thumbnail { Image(nsImage: thumbnail).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.panel) }
            else { Label("图片无法预览", systemImage: "photo").padding() }
        case .file:
            if let thumbnail {
                VStack(alignment: .leading, spacing: 8) {
                    Image(nsImage: thumbnail).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Label(clip.title, systemImage: "doc")
                        .font(.system(size: 12, weight: .medium)).lineLimit(1)
                        .padding(.horizontal, 12).padding(.bottom, 10)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.panel)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if let fileIcon {
                        Image(nsImage: fileIcon).resizable().frame(width: 52, height: 52)
                    }
                    Text(clip.title).font(.system(size: 15, weight: .medium)).lineLimit(2)
                    Text(clip.fileCount > 1 ? "以及另外 \(clip.fileCount - 1) 个文件" : clip.fileURLs.first?.deletingLastPathComponent().path ?? "")
                        .font(.system(size: 10)).foregroundStyle(Theme.muted).lineLimit(2)
                }.padding(18)
            }
        case .code:
            Text(String(clip.text.prefix(1200))).font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.codeInk).lineSpacing(5).padding(17)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Theme.color(.code).opacity(0.07))
        case .text:
            Text(String(clip.text.prefix(1600))).font(.system(size: 12)).lineSpacing(7).foregroundStyle(Theme.ink.opacity(0.83)).padding(18)
        }
    }
    private var colorForeground: Color {
        let value = UInt64(clip.text.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).prefix(6), radix: 16) ?? 0
        let luminance = Double((value >> 16) & 255) * 0.299 + Double((value >> 8) & 255) * 0.587 + Double(value & 255) * 0.114
        return luminance > 150 ? .black.opacity(0.65) : .white
    }
}

struct ClipDetail: View {
    let clip: Clip
    var copy: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Label(clip.kind.label, systemImage: clip.kind.symbol).font(.title2.weight(.semibold))
                Spacer()
                Text(clip.source).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    let image = clip.image
                    if let image { Image(nsImage: image).resizable().scaledToFit() }
                    if clip.kind == .file || image == nil {
                        Text(clip.kind == .file ? clip.fileURLs.map(\.path).joined(separator: "\n") : clip.text)
                            .font(clip.kind == .code ? .system(.body, design: .monospaced) : .body)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.frame(minHeight: 170, maxHeight: 280).padding(16).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("复制") { copy(); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(26).frame(width: 580)
    }
}

struct SettingsView: View {
    @ObservedObject var store: ClipboardStore
    var dismiss: () -> Void
    @State private var confirmClear = false
    @State private var loginEnabled = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @State private var apiKeyDraft = ""
    @State private var connectionResult: String?
    @ObservedObject private var permission = AccessibilityPermission.shared
    private var accessibilityGranted: Bool { permission.isGranted }
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Image(systemName: "square.on.square.fill").foregroundStyle(Theme.accent)
                Text("Cliplet 设置").font(.title2.weight(.semibold))
                Spacer()
                Text("1.0").foregroundStyle(.tertiary)
            }
            Form {
                Section("使用习惯") {
                    HStack(alignment: .center) {
                        Text("唤出剪切板")
                        Spacer()
                        ShortcutRecorder(shortcut: $store.hotKey).frame(width: 132, height: 28)
                    }.frame(height: 32)
                    Text("点击按键框后输入新组合键；至少包含一个修饰键。按 Delete 恢复 ⇧⌘V，按 Esc 取消。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let shortcutError = store.shortcutError {
                        Text(shortcutError).font(.caption).foregroundStyle(.orange)
                    }
                    Toggle("登录时启动", isOn: $loginEnabled).onChange(of: loginEnabled) { _, value in
                        do {
                            if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            if SMAppService.mainApp.status == .requiresApproval { loginError = "请在系统设置 → 通用 → 登录项中允许 Cliplet。" }
                        } catch { loginError = error.localizedDescription; loginEnabled = SMAppService.mainApp.status == .enabled }
                    }
                    if let loginError { Text(loginError).font(.caption).foregroundStyle(.orange) }
                    Toggle("直接粘贴到原应用", isOn: Binding(
                        get: { AccessibilityPermission.effectiveEnabled(requested: store.directPaste, granted: accessibilityGranted) },
                        set: { enabled in
                            store.directPaste = enabled
                            if enabled && !permission.refresh() { permission.request() }
                        }))
                    HStack {
                        Text(accessibilityGranted ? (store.directPaste ? "已授权，取用卡片将粘贴到原应用。" : "已授权；打开上方开关后自动粘贴。") : (store.directPaste ? "未授权 · 等待授权后启用，当前仅复制。" : "未授权 · 当前仅复制。"))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(accessibilityGranted ? "检查权限" : "授权并启用…") {
                            if !accessibilityGranted { store.directPaste = true; permission.request() }
                            else { permission.refresh() }
                        }
                    }
                    if !accessibilityGranted && store.directPaste {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("当前应用未获授权。若系统中已开启 Cliplet，请移除旧条目后重新添加当前应用，再重启 Cliplet。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("在 Finder 中显示当前应用") {
                                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                            }
                            Button("取消等待授权") { store.directPaste = false }
                        }
                    }
                }
                Section("隐私与存储") {
                    Picker("自动清理历史", selection: $store.retention) {
                        ForEach(HistoryRetention.allCases) { period in Text(period.label).tag(period) }
                    }
                    Text("按最后复制时间清理，默认一个月；更改周期后立即生效。收藏和分组内容保留。").font(.caption).foregroundStyle(.secondary)
                    Toggle("暂停剪切板记录", isOn: $store.paused)
                    Text("忽略以下应用（Bundle ID，每行一个）").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $store.excludedApps).font(.system(size: 11, design: .monospaced)).frame(height: 63)
                    Text("仅本地保存，列表分页加载，完整内容按需读取。永不清理时历史会持续占用磁盘。单次超过 20 MB 的内容不记录；跳过带有敏感标记的内容。").font(.caption).foregroundStyle(.secondary)
                    Button("清空未收藏的历史…", role: .destructive) { confirmClear = true }
                }
                Section("Jev 智能推荐") {
                    Toggle("启用 Jev 推荐", isOn: $store.jevEnabled)
                    Text("Jev 是 TypeSafe 的 System One 模型。开启后，Cliplet 会把当前应用上下文和最近的剪切板条目摘要发送给它，由它推断你接下来最可能粘贴哪一条；关闭时不会发出任何请求。")
                        .font(.caption).foregroundStyle(.secondary)
                    if store.jevEnabled { jevSettings }
                }
            }.formStyle(.grouped)
            HStack {
                Text("让每一次复制，都有迹可循。").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { permission.refresh() }
        .alert("清空剪切板历史？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { store.clearHistory() }
        } message: { Text("收藏和分组中的内容会保留，其余历史将被永久删除。") }
    }
    @ViewBuilder private var jevSettings: some View {
        Picker("供应商", selection: $store.jevProvider) {
            ForEach(JevProvider.allCases) { provider in Text(provider.label).tag(provider) }
        }
        Text(store.jevProvider.detail).font(.caption).foregroundStyle(.secondary)
        if store.jevProvider == .custom {
            TextField("服务地址", text: $store.jevBaseURL, prompt: Text("https://your-gateway"))
                .textFieldStyle(.roundedBorder)
        }
        HStack(spacing: 8) {
            SecureField("API Key", text: $apiKeyDraft,
                        prompt: Text(store.hasJevAPIKey ? "已加密保存 · 输入可替换" : "sk-…"))
                .textFieldStyle(.roundedBorder)
            Button("保存") {
                if store.saveJevAPIKey(apiKeyDraft) { apiKeyDraft = ""; connectionResult = "已保存到 ~/.config/Cliplet（AES-GCM，绑定本机）" }
            }.disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if store.hasJevAPIKey {
                Button("清除") { store.saveJevAPIKey(""); connectionResult = "已清除密钥" }
            }
        }
        if let error = store.jevKeyError { Text(error).font(.caption).foregroundStyle(.orange) }
        HStack(spacing: 8) {
            TextField("模型", text: $store.jevModel, prompt: Text(JevClient.Configuration.defaultModel))
                .textFieldStyle(.roundedBorder).frame(width: 150)
            Button(store.jevRunning ? "测试中…" : "测试连接") {
                Task { connectionResult = await store.testJevConnection() }
            }.disabled(store.jevRunning)
            if let connectionResult {
                Text(connectionResult).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        HStack(alignment: .center) {
            Text("手动触发键")
            Spacer()
            ShortcutRecorder(shortcut: $store.jevTriggerHotKey).frame(width: 132, height: 28)
        }.frame(height: 32)
        Toggle("切换到输入框时自动推荐", isOn: $store.jevAutoOnFocus)
        Text("需要辅助功能权限；仅在切到可输入控件时触发，并做去重与节流（最快 \(Int(ClipboardStore.jevMinimumInterval)) 秒一次）。")
            .font(.caption).foregroundStyle(.secondary)
        Toggle("把窗口标题与焦点输入框文本一起发送", isOn: $store.jevIncludeFocusDetail)
        Text(store.jevIncludeFocusDetail
             ? "会额外发送窗口标题和输入框附近的文本，推断更准，但发送的内容也更多。输入框中的内容按密码框规则跳过。"
             : "只发送应用名与 Bundle ID。开启后可提升准确率，但会发送更多上下文。")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Text("置信度门槛 \(store.jevThreshold, specifier: "%.2f")")
            Slider(value: $store.jevThreshold, in: 0.3...0.95, step: 0.05).frame(width: 160)
            Spacer()
            Text("候选条数 \(store.jevCandidateLimit)").monospacedDigit()
            Stepper("", value: $store.jevCandidateLimit,
                    in: JevRequestBuilder.candidateLimitRange).labelsHidden()
        }
        Text("低于门槛时不打扰你。候选越多越准，请求也越大。").font(.caption).foregroundStyle(.secondary)
        Toggle("有推荐时自动弹出浮窗", isOn: $store.jevAutoPopover)
        HStack {
            Text("浮窗停留 \(store.jevPopoverSeconds) 秒")
            Slider(value: Binding(get: { Double(store.jevPopoverSeconds) },
                                  set: { store.jevPopoverSeconds = Int($0) }), in: 3...60, step: 1).frame(width: 160)
            Spacer()
        }
        VStack(alignment: .leading, spacing: 4) {
            Label("隐私说明", systemImage: "exclamationmark.shield").font(.caption.weight(.semibold))
            Text("开启 Jev 后，剪切板内容会离开本机：条目摘要、应用名（可选窗口标题与输入框文本）会发送到你配置的服务地址。密码、令牌等敏感串在发送前会被掩码；被判定为敏感的内容在界面上也只显示掩码，粘贴时仍是原文。推荐结果由第三方模型给出，请自行确认。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
