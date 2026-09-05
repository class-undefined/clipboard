import SwiftUI
import AppKit
import ApplicationServices
import ServiceManagement

struct ClipboardView: View {
    @ObservedObject var store: ClipboardStore
    var useClip: (Clip, Bool) -> Void
    var dismiss: () -> Void
    @FocusState private var searchFocused: Bool
    @State private var showSettings = false
    @State private var showBoard = false
    @State private var boardName = ""
    @State private var preview: Clip?

    var body: some View {
        VStack(spacing: 0) {
            topbar
            Rectangle().fill(Theme.ink.opacity(0.07)).frame(height: 1).padding(.horizontal, 26)
            heading
            if store.filtered.isEmpty { emptyState } else { cards }
            footer
        }
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Color(hex: "F7F5F4").opacity(0.88)
                VStack { Color.white.opacity(0.4).frame(height: 80); Spacer() }
            }
        }
        .foregroundStyle(Theme.ink)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.8), lineWidth: 1))
        .environment(\.colorScheme, .light)
        .buttonStyle(QuietButton())
        .onReceive(NotificationCenter.default.publisher(for: .focusClipSearch)) { _ in searchFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: .previewClip)) { _ in preview = store.selected }
        .onChange(of: store.query) { _, _ in store.selectedID = store.filtered.first?.id }
        .onChange(of: store.selection) { _, _ in store.selectedID = store.filtered.first?.id }
        .onChange(of: store.kindFilter) { _, _ in store.selectedID = store.filtered.first?.id }
        .sheet(isPresented: $showSettings) { SettingsView(store: store) }
        .sheet(item: $preview) { clip in ClipDetail(clip: clip, copy: { useClip(clip, false) }) }
        .sheet(isPresented: $showBoard) { boardSheet }
    }

    private var topbar: some View {
        HStack(spacing: 22) {
            HStack(spacing: 9) {
                Image(systemName: "square.on.square.fill").font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.accent)
                Text("cliplet").font(.system(size: 24, weight: .bold, design: .rounded)).tracking(-1)
            }.padding(.trailing, 9)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    tab("剪切板历史", icon: "clock.arrow.circlepath", id: "history", color: Theme.accent)
                    tab("收藏", icon: "pin", id: "pinned", color: Theme.accent)
                    ForEach(store.boards) { board in
                        tab(board.name, icon: "circle.fill", id: board.id.uuidString, color: Theme.boardColors[board.colorIndex % 5])
                            .contextMenu { Button("删除分组（保留内容）", role: .destructive) { store.deleteBoard(board) } }
                    }
                    Button { showBoard = true } label: {
                        Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 28, height: 30)
                    }.help("新建分组")
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(Theme.muted)
                TextField("搜索你的剪切板…", text: $store.query).textFieldStyle(.plain).font(.system(size: 12)).focused($searchFocused)
                if !store.query.isEmpty {
                    Button { store.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted) }
                } else { Keycap(text: "⌘ F") }
            }
            .padding(.horizontal, 11).frame(width: 235, height: 34)
            .background(.white.opacity(0.8), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.ink.opacity(0.07), lineWidth: 1))
            Button { showSettings = true } label: { Image(systemName: "gearshape").font(.system(size: 17)).foregroundStyle(Theme.muted) }.help("设置")
            Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.muted) }.help("收起 · Esc")
        }
        .padding(.horizontal, 28).frame(height: 76)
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
            .foregroundStyle(store.selection == id ? Theme.accent : Theme.ink.opacity(0.7))
            .padding(.horizontal, 13).frame(height: 34)
            .background(store.selection == id ? Color.white : .clear, in: RoundedRectangle(cornerRadius: 9))
            .shadow(color: .black.opacity(store.selection == id ? 0.04 : 0), radius: 5, y: 2)
        }
    }
    private var heading: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 10) {
                    Text(store.heading).font(.system(size: 21, weight: .semibold)).tracking(-0.6)
                    if store.demo {
                        Text("演示模式").font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.accent)
                            .padding(.horizontal, 7).padding(.vertical, 4).background(Theme.accent.opacity(0.1), in: Capsule())
                    }
                }
                Text(store.query.isEmpty ? "\(store.filtered.count) 条内容  ·  随时找回，接着创造" : "找到 \(store.filtered.count) 条与「\(store.query)」相关的内容")
                    .font(.system(size: 11)).foregroundStyle(Theme.muted)
            }
            Spacer()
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
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }.font(.system(size: 11)).foregroundStyle(Theme.ink.opacity(0.65))
                    .padding(.horizontal, 12).padding(.vertical, 8).background(.white.opacity(0.65), in: Capsule())
            }.menuStyle(.borderlessButton).fixedSize()
        }.padding(.horizontal, 30).padding(.top, 22).padding(.bottom, 16)
    }
    private var cards: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(Array(store.filtered.enumerated()), id: \.element.id) { index, clip in
                        ClipCard(clip: clip, index: index, selected: store.selected?.id == clip.id, pin: { store.pin(clip) })
                            .id(clip.id)
                            .onTapGesture(count: 2) { useClip(clip, false) }
                            .onTapGesture { store.selectedID = clip.id; searchFocused = false }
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
                    }
                }.padding(.horizontal, 30).padding(.top, 4).padding(.bottom, 15)
            }
            .onChange(of: store.selectedID) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(id) } }
            }
        }
    }
    private var emptyState: some View {
        HStack(spacing: 34) {
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(Theme.accent.opacity(0.12)).frame(width: 110, height: 130).rotationEffect(.degrees(-13)).offset(x: -12)
                RoundedRectangle(cornerRadius: 14).fill(.white).frame(width: 110, height: 130).rotationEffect(.degrees(8)).shadow(color: Theme.ink.opacity(0.05), radius: 10, y: 4)
                Image(systemName: store.query.isEmpty ? "doc.on.clipboard" : "magnifyingglass").font(.system(size: 35, weight: .light)).foregroundStyle(Theme.accent)
            }
            VStack(alignment: .leading, spacing: 12) {
                Text(store.query.isEmpty && store.kindFilter == nil ? (store.selection == "history" ? "从一次 ⌘C 开始。" : "把值得留下的，放在这里。") : "暂时没有找到内容").font(.system(size: 22, weight: .medium))
                Text(store.query.isEmpty && store.kindFilter == nil ? (store.selection == "history" ? "复制文本、链接或图片，Cliplet 会为你记住。\n按 ⇧⌘V，随时唤回你的灵感。" : "在历史卡片上右键，收藏或移到这个分组。") : "试试其他关键词，或清除类型筛选。")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted).lineSpacing(6)
                if !store.query.isEmpty || store.kindFilter != nil {
                    Button("清除筛选") { store.query = ""; store.kindFilter = nil }.foregroundStyle(Theme.accent)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var footer: some View {
        HStack(spacing: 8) {
            Button { store.paused.toggle() } label: {
                HStack(spacing: 6) {
                    Circle().fill(store.paused ? Color.orange : Color(hex: "88AC97")).frame(width: 5, height: 5)
                    Text(store.demo ? "示例内容 · 不记录剪切板" : (store.paused ? "已暂停记录" : "正在记录"))
                }
            }.help(store.paused ? "点击继续记录" : "点击暂停记录")
            Text("·").padding(.horizontal, 3)
            Image(systemName: "internaldrive").font(.system(size: 10))
            Text("仅保存在本机")
            Spacer()
            if let error = store.storageError {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(error).lineLimit(1).help(error)
            } else if let toast = store.toast {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(hex: "78A28B"))
                Text(toast).foregroundStyle(Theme.ink)
            } else {
                Keycap(text: "← →"); Text("选择").padding(.trailing, 10)
                Keycap(text: "空格"); Text("预览").padding(.trailing, 10)
                Keycap(text: "↵"); Text(store.directPaste ? "粘贴" : "复制").padding(.trailing, 10)
                Keycap(text: "⌘ 1–9"); Text("快速取用")
            }
        }.font(.system(size: 10)).foregroundStyle(Theme.muted)
            .padding(.horizontal, 30).frame(height: 43)
            .background(.white.opacity(0.28))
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
    let index: Int
    let selected: Bool
    var pin: () -> Void
    @State private var hovered = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                sourceIcon
                VStack(alignment: .leading, spacing: 4) {
                    Text(clip.source).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    Text(clip.kind.label).font(.system(size: 9)).opacity(0.8)
                }
                Spacer()
                Button(action: pin) {
                    Image(systemName: clip.isPinned ? "pin.fill" : "pin").font(.system(size: 11))
                        .opacity(clip.isPinned || hovered ? 1 : 0.45).frame(width: 23, height: 27)
                }.help(clip.isPinned ? "取消收藏" : "收藏")
            }.foregroundStyle(.white).padding(.horizontal, 15).frame(height: 61)
                .background(LinearGradient(colors: [Theme.color(clip.kind), Theme.color(clip.kind).opacity(0.88)], startPoint: .topLeading, endPoint: .bottomTrailing))
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped()
            HStack(spacing: 5) {
                Text(clip.createdAt, style: .relative).lineLimit(1)
                Spacer()
                if clip.kind == .text || clip.kind == .code { Text("\(clip.text.count) 字符") }
                else { Text(clip.kind == .file ? "\(clip.fileURLs.count) 个文件" : clip.kind.label) }
                if index < 9 {
                    Text("⌘\(index + 1)").font(.system(size: 9, weight: .medium)).padding(.leading, 6).opacity(selected ? 1 : 0.5)
                }
            }.font(.system(size: 9)).foregroundStyle(Theme.muted).padding(.horizontal, 14).frame(height: 32)
        }
        .frame(width: 234, height: 260)
        .background(.white)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Theme.accent : Theme.ink.opacity(0.05), lineWidth: selected ? 2 : 1))
        .shadow(color: Theme.ink.opacity(selected ? 0.08 : 0.035), radius: selected ? 8 : 4, y: 4)
        .offset(y: hovered ? -2 : 0)
        .animation(.easeOut(duration: 0.15), value: hovered)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(clip.kind.label)，\(clip.source)，\(clip.title)")
    }
    private var sourceIcon: some View {
        Group {
            if let bundle = clip.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().interpolation(.high)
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
            if let image = clip.image { Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(hex: "F2F0ED")) }
            else { Label("图片无法预览", systemImage: "photo").padding() }
        case .file:
            VStack(alignment: .leading, spacing: 12) {
                if let url = clip.fileURLs.first {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 52, height: 52)
                }
                Text(clip.title).font(.system(size: 15, weight: .medium)).lineLimit(2)
                Text(clip.fileURLs.count > 1 ? "以及另外 \(clip.fileURLs.count - 1) 个文件" : clip.fileURLs.first?.deletingLastPathComponent().path ?? "")
                    .font(.system(size: 10)).foregroundStyle(Theme.muted).lineLimit(2)
            }.padding(18)
        case .code:
            Text(String(clip.text.prefix(1200))).font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Color(hex: "77628E")).lineSpacing(5).padding(17)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Color(hex: "FAF8FC"))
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
                if let image = clip.image { Image(nsImage: image).resizable().scaledToFit() }
                else { Text(clip.kind == .file ? clip.fileURLs.map(\.path).joined(separator: "\n") : clip.text)
                    .font(clip.kind == .code ? .system(.body, design: .monospaced) : .body)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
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
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    @State private var loginEnabled = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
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
                    LabeledContent("唤出剪切板") { Text("⇧ ⌘ V").font(.system(.body, design: .monospaced)) }
                    Toggle("登录时启动", isOn: $loginEnabled).onChange(of: loginEnabled) { _, value in
                        do {
                            if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            if SMAppService.mainApp.status == .requiresApproval { loginError = "请在系统设置 → 通用 → 登录项中允许 Cliplet。" }
                        } catch { loginError = error.localizedDescription; loginEnabled = SMAppService.mainApp.status == .enabled }
                    }
                    if let loginError { Text(loginError).font(.caption).foregroundStyle(.orange) }
                    Toggle("直接粘贴到原应用", isOn: $store.directPaste)
                    HStack {
                        Text("默认只复制；直接粘贴需要辅助功能权限。").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("授权…") {
                            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                            _ = AXIsProcessTrustedWithOptions(options)
                        }
                    }
                }
                Section("隐私与存储") {
                    Toggle("暂停剪切板记录", isOn: $store.paused)
                    Text("忽略以下应用（Bundle ID，每行一个）").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $store.excludedApps).font(.system(size: 11, design: .monospaced)).frame(height: 63)
                    Text("仅本地保存，最多 300 条 / 64 MB。收藏与分组内容不自动清理。单次超过 20 MB 的内容不记录；跳过带有敏感标记的内容。").font(.caption).foregroundStyle(.secondary)
                    Button("清空未收藏的历史…", role: .destructive) { confirmClear = true }
                }
            }.formStyle(.grouped)
            HStack {
                Text("让每一次复制，都有迹可循。").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 540, height: 580)
        .alert("清空剪切板历史？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { store.clearHistory() }
        } message: { Text("收藏和分组中的内容会保留，其余历史将被永久删除。") }
    }
}
