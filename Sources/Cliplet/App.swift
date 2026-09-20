import AppKit
import SwiftUI
import Carbon
import ApplicationServices
import Combine

@main
struct ClipletMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(CommandLine.arguments.contains("--demo") ? .regular : .accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class ClipboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store = ClipboardStore(demo: CommandLine.arguments.contains("--demo"))
    private var panel: ClipboardPanel!
    private var preferences: PreferencesWindowController?
    private var statusItem: NSStatusItem!
    private var panelHotKey: GlobalHotKey?
    private var panelHotKeyShortcut: HotKeyShortcut?
    private var jevHotKey: GlobalHotKey?
    private var jevHotKeyShortcut: HotKeyShortcut?
    private var observers: [AnyCancellable] = []
    private var ignoreHotKeyUntil = Date.distantPast
    private var keyMonitor: Any?
    private var suggestionPanel: SuggestionPanelController?
    private var previousApp: NSRunningApplication?
    private var pasteTask: Task<Void, Never>?
    private var statusIcon: StatusIcon?
    private var copyObserver: AnyCancellable?
    private var visibilityGeneration = 0
    private var isHiding = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenu()
        panel = ClipboardPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Cliplet"
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        if store.demo && CommandLine.arguments.contains("--demo-dark") {
            panel.appearance = NSAppearance(named: .darkAqua)
        }
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: ClipboardView(store: store, useClip: { [weak self] clip, plain in
            self?.useFromPanel(clip, plain: plain)
        }, dismiss: { [weak self] in self?.hide() }, openSettings: { [weak self] in self?.showSettings() })
            .environment(\.demoReducedEffects, store.demo && CommandLine.arguments.contains("--demo-reduced-effects")))
        setupHotKeys()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isKeyWindow, self.panel.attachedSheet == nil else { return event }
            if event.keyCode == 53 { self.hide(); return nil }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains(.command), let char = event.charactersIgnoringModifiers,
               let number = Int(char), (1...9).contains(number), let clip = self.store.numberedClip(number) {
                self.useFromPanel(clip, plain: flags.contains(.shift))
                return nil
            }
            if flags.contains(.command), event.charactersIgnoringModifiers == "f" {
                NotificationCenter.default.post(name: .focusClipSearch, object: nil)
                return nil
            }
            let editing = (self.panel.firstResponder as? NSTextView)?.isFieldEditor == true
            if event.keyCode == 36, let active = self.store.selected {
                self.useFromPanel(active, plain: flags.contains(.shift)); return nil
            }
            if !editing {
                if event.keyCode == 123 { self.store.step(-1); return nil }
                if event.keyCode == 124 { self.store.step(1); return nil }
                if event.keyCode == 49 {
                    NotificationCenter.default.post(name: .previewClip, object: nil); return nil
                }
                if event.keyCode == 51, flags.contains(.command), let selected = self.store.selected {
                    self.store.delete(selected); return nil
                }
            }
            return event
        }
        let snapshotting = CommandLine.arguments.contains("--snapshot")
        show(takeFocus: !snapshotting)
        if store.demo && !snapshotting { NSApp.activate(ignoringOtherApps: true) }
        if store.demo && CommandLine.arguments.contains("--demo-suggestion") {
            // 演示模式没有真实指针可依，借主面板右下角当锚点，落点由浮窗自己翻边决定。
            let frame = panel.frame
            showSuggestionPanel(mouse: NSPoint(x: frame.maxX - 40, y: frame.midY))
        }
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > index + 1 {
            let path = CommandLine.arguments[index + 1]
            let suggestionSnapshot = store.demo && CommandLine.arguments.contains("--demo-suggestion")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                let target = suggestionSnapshot
                    ? self?.suggestionPanel?.contentView
                    : self?.panel.contentView
                guard let view = target, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                do {
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                } catch { fputs("Snapshot failed: \(error)\n", stderr) }
            }
        }
    }
    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: "Cliplet 剪切板")
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        if let button = statusItem.button { statusIcon = StatusIcon(button: button) }
        copyObserver = store.didCopy.sink { [weak self] in self?.statusIcon?.play() }

        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Cliplet", action: #selector(showAbout), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 Cliplet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        for (title, selector, key) in [("撤销", "undo:", "z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: Selector(selector), keyEquivalent: key)
        }
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }
    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            // Jev 关着时也保留这两项：点了会弹出说明原因的浮窗，比把入口藏起来好排查。
            if let suggestion = store.suggestion {
                let item = menu.addItem(withTitle: "✦ Jev 推荐：\(suggestion.title)", action: #selector(showSuggestionFromMenu), keyEquivalent: "")
                item.target = self
            }
            let ask = menu.addItem(withTitle: store.jevRunning ? "Jev 正在推断…"
                                    : (store.suggestion == nil ? "✦ 让 Jev 推荐" : "✦ 让 Jev 重新推荐"),
                                   action: #selector(askJevFromMenu), keyEquivalent: "")
            ask.target = self
            ask.isEnabled = !store.jevRunning
            menu.addItem(.separator())
            let open = menu.addItem(withTitle: "打开 Cliplet     \(store.hotKey.display)", action: #selector(toggle), keyEquivalent: "")
            open.target = self
            let pause = menu.addItem(withTitle: store.paused ? "继续记录" : "暂停记录", action: #selector(togglePause), keyEquivalent: "")
            pause.target = self
            menu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",").target = self
            menu.addItem(withTitle: "关于 Cliplet", action: #selector(showAbout), keyEquivalent: "").target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: "退出 Cliplet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else { toggle() }
    }
    @objc private func showSettings() { openPreferences(about: false) }
    /// 菜单里写着「重新推荐」时就真的重新推断，不要复用上一次的结果。
    @objc private func askJevFromMenu() { requestJevFromUser(force: store.suggestion != nil) }
    @objc private func showSuggestionFromMenu() { showSuggestionPanel(mouse: NSEvent.mouseLocation) }
    @objc private func showAbout() { openPreferences(about: true) }
    private func openPreferences(about: Bool) {
        let screen = panel.screen ?? NSScreen.main!
        hide(animated: false)
        if preferences == nil { preferences = PreferencesWindowController(store: store) }
        preferences?.present(about: about, on: screen)
    }
    @objc func toggle() { panel.isVisible && !isHiding ? hide() : show() }
    @objc private func togglePause() { store.paused.toggle() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    private func show(takeFocus: Bool = true) {
        pasteTask?.cancel()
        let active = NSWorkspace.shared.frontmostApplication
        if active?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = active }
        let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main!
        visibilityGeneration &+= 1
        isHiding = false
        let wasVisible = panel.isVisible
        var frame = PanelLayout.frame(screen: screen.frame, visible: screen.visibleFrame)
        if store.demo && CommandLine.arguments.contains("--demo-compact") {
            frame.size = NSSize(width: min(800, frame.width), height: min(392, frame.height))
            frame.origin.x = screen.frame.midX - frame.width / 2
        }
        panel.setFrame(frame, display: true)
        let animate = !reduceWindowMotion && takeFocus
        if !wasVisible { panel.alphaValue = animate ? 0 : 1 }
        if takeFocus { panel.makeKeyAndOrderFront(nil) } else { panel.orderFront(nil) }
        suggestionPanel?.close()
        store.selectedID = store.filtered.first?.id
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animate ? 0.18 : 0
            panel.animator().alphaValue = 1
        }
    }
    private func hide(animated: Bool = true) {
        if !animated {
            visibilityGeneration &+= 1
            panel.orderOut(nil)
            panel.alphaValue = 1
            isHiding = false
            return
        }
        guard panel.isVisible, !isHiding else { return }
        visibilityGeneration &+= 1
        let generation = visibilityGeneration
        isHiding = true
        let animate = animated && !reduceWindowMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animate ? 0.12 : 0
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.visibilityGeneration == generation else { return }
                self.panel.orderOut(nil)
                self.isHiding = false
                self.panel.alphaValue = 1
            }
        }
    }
    private var reduceWindowMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ||
            (store.demo && CommandLine.arguments.contains("--demo-reduced-effects"))
    }
    func windowDidResignKey(_ notification: Notification) {
        guard panel.attachedSheet == nil else { return }
        hide()
    }
    /// 取用一条内容。返回非 nil 表示直接粘贴没有发生，调用方负责把这句话说给用户听：
    /// 主面板放进底栏 toast，浮窗留在面板里（关掉面板会让失败看起来像没反应）。
    /// `restorePanel` 决定粘贴失败时要不要把主面板唤回来，浮窗路径不需要。
    @discardableResult
    private func use(_ clip: Clip, plain: Bool, restorePanel: Bool = true) -> String? {
        guard store.copy(clip, plain: plain) else { return "复制失败，请重试" }
        guard store.directPaste else { return "已复制，回到目标应用按 ⌘V" }
        guard AccessibilityPermission.shared.refresh() else {
            return "已复制。直接粘贴需在设置中开启辅助功能权限"
        }
        guard let target = previousApp, !target.isTerminated else {
            return "已复制，请回到目标应用按 ⌘V"
        }
        hide(animated: false)
        pasteTask?.cancel()
        pasteTask = Task { [weak self] in
            guard let self else { return }
            guard target.activate(options: []) else {
                self.finishPaste("已复制，无法激活原应用，请手动按 ⌘V", restorePanel: restorePanel)
                return
            }
            var readySamples = 0
            for _ in 0..<40 {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard !Task.isCancelled else { return }
                let ready = PasteReadiness.canSend(target: target.processIdentifier,
                    frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    terminated: target.isTerminated,
                    modifiers: CGEventSource.flagsState(.combinedSessionState))
                readySamples = ready ? readySamples + 1 : 0
                guard readySamples >= 2 else { continue }
                guard AccessibilityPermission.shared.refresh(),
                      let source = CGEventSource(stateID: .privateState),
                      let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { break }
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.postToPid(target.processIdentifier)
                up.postToPid(target.processIdentifier)
                return
            }
            self.finishPaste("已复制，原应用未就绪或按键尚未松开，请回到原应用按 ⌘V", restorePanel: restorePanel)
        }
        return nil
    }

    /// 主面板里的取用：失败文案进底栏 toast。
    private func useFromPanel(_ clip: Clip, plain: Bool) {
        if let message = use(clip, plain: plain) { store.notify(message) }
    }
    /// 粘贴链路自己走完之后才发现的失败。主面板要被唤回来，否则用户只看到桌面。
    private func finishPaste(_ message: String, restorePanel: Bool) {
        store.notify(message)
        if restorePanel { show() }
    }
    private func setupHotKeys() {
        applyPanelHotKey(store.hotKey, initial: true)
        applyJevHotKey(store.jevTriggerHotKey, initial: true)
        store.$hotKey.dropFirst().sink { [weak self] in self?.applyPanelHotKey($0, initial: false) }.store(in: &observers)
        store.$jevTriggerHotKey.dropFirst().sink { [weak self] in self?.applyJevHotKey($0, initial: false) }.store(in: &observers)
        // 订阅 `didChangeJevState` 而不是 `$suggestion`：`@Published` 在赋值前发值，
        // 订阅方读到的会是旧值——这正是上一版浮窗永远不弹的原因。
        store.didChangeJevState.sink { [weak self] in self?.jevStateChanged() }.store(in: &observers)
    }
    private func applyPanelHotKey(_ value: HotKeyShortcut, initial: Bool) {
        guard value != panelHotKeyShortcut else { return }
        guard let hotKey = HotKeyCenter.shared.register(value, onTrigger: { [weak self] in
            guard let self, Date() >= self.ignoreHotKeyUntil else { return }
            self.toggle()
        }) else {
            let message = "快捷键 \(value.display) 已被其他应用占用"
            store.shortcutError = message
            if !initial { store.notify(message) }
            if let previous = panelHotKeyShortcut { store.hotKey = previous }
            return
        }
        if let panelHotKey { HotKeyCenter.shared.unregister(panelHotKey) }
        panelHotKey = hotKey
        panelHotKeyShortcut = value
        ignoreHotKeyUntil = Date().addingTimeInterval(0.35)
        store.shortcutError = nil
    }
    private func applyJevHotKey(_ value: HotKeyShortcut, initial: Bool) {
        guard value != jevHotKeyShortcut else { return }
        guard let hotKey = HotKeyCenter.shared.register(value, onTrigger: { [weak self] in
            self?.requestJevFromUser()
        }) else {
            store.notify("快捷键 \(value.display) 已被其他应用占用，Jev 手动触发未生效")
            if let previous = jevHotKeyShortcut { store.jevTriggerHotKey = previous }
            return
        }
        if let jevHotKey { HotKeyCenter.shared.unregister(jevHotKey) }
        jevHotKey = hotKey
        jevHotKeyShortcut = value
    }

    // MARK: - Jev

    /// 用户明确要求的触发（快捷键 / 菜单 / 浮窗重问）。主面板让位给浮窗，
    /// 浮窗在指针旁弹出，无论有没有推荐都会给出一种终态。
    private func requestJevFromUser(force: Bool = false) {
        rememberTargetApp()
        store.requestSuggestion(force: force)
        showSuggestionPanel(mouse: NSEvent.mouseLocation)
    }
    private func showSuggestionPanel(mouse: NSPoint) {
        let controller = suggestionPanel ?? SuggestionPanelController(store: store)
        controller.paste = { [weak self] clip in
            self?.use(clip, plain: false, restorePanel: false) ?? "无法取用这条内容"
        }
        controller.retry = { [weak self] in self?.requestJevFromUser(force: true) }
        suggestionPanel = controller
        hide(animated: false)
        controller.show(mouse: mouse)
    }
    /// 浮窗与主面板都不激活 Cliplet，当前最前应用就是粘贴目标。
    private func rememberTargetApp() {
        let active = NSWorkspace.shared.frontmostApplication
        guard active?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        previousApp = active
    }
    /// 菜单栏图标与浮窗都跟着 Jev 状态走。图标归 `StatusIcon` 独占，
    /// 不再有 `button.image` 与子视图两份图标叠在一起的问题。
    private func jevStateChanged() {
        statusIcon?.apply(StatusIconState(loading: store.jevRunning,
                                          hasSuggestion: store.suggestion != nil))
        suggestionPanel?.refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pasteTask?.cancel()
        store.flush()
        suggestionPanel?.close()
        if let panelHotKey { HotKeyCenter.shared.unregister(panelHotKey) }
        if let jevHotKey { HotKeyCenter.shared.unregister(jevHotKey) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }
}

extension Notification.Name {
    static let focusClipSearch = Notification.Name("Cliplet.focusSearch")
    static let previewClip = Notification.Name("Cliplet.preview")
}
