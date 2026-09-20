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
    private var focusWatcher: FocusWatcher?
    private var focusWatcherRunning = false
    private var suggestionPopover: SuggestionPopoverController?
    private var previousApp: NSRunningApplication?
    private var pasteTask: Task<Void, Never>?
    private var copyFeedback: CopyFeedback?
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
            self?.use(clip, plain: plain)
        }, dismiss: { [weak self] in self?.hide() }, openSettings: { [weak self] in self?.showSettings() })
            .environment(\.demoReducedEffects, store.demo && CommandLine.arguments.contains("--demo-reduced-effects")))
        setupHotKeys()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isKeyWindow, self.panel.attachedSheet == nil else { return event }
            if event.keyCode == 53 { self.hide(); return nil }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains(.command), let char = event.charactersIgnoringModifiers,
               let number = Int(char), (1...9).contains(number), let clip = self.store.numberedClip(number) {
                self.use(clip, plain: flags.contains(.shift))
                return nil
            }
            if flags.contains(.command), event.charactersIgnoringModifiers == "f" {
                NotificationCenter.default.post(name: .focusClipSearch, object: nil)
                return nil
            }
            let editing = (self.panel.firstResponder as? NSTextView)?.isFieldEditor == true
            if event.keyCode == 36, let active = self.store.activeClip {
                self.use(active, plain: flags.contains(.shift)); return nil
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
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > index + 1 {
            let path = CommandLine.arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let view = self?.panel.contentView,
                      let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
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
        if let button = statusItem.button { copyFeedback = CopyFeedback(button: button) }
        copyObserver = store.didCopy.sink { [weak self] in self?.copyFeedback?.play() }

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
            if let suggestion = store.suggestion {
                let item = menu.addItem(withTitle: "✦ Jev 推荐：\(suggestion.title)", action: #selector(showSuggestionFromMenu), keyEquivalent: "")
                item.target = self
                menu.addItem(.separator())
            }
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
        suggestionPopover?.close()
        store.selectedID = store.filtered.first?.id
        store.suggestionFocused = store.hasSuggestionSlot
        if store.jevEnabled && !store.demo {
            let target = previousApp
            store.requestSuggestion(trigger: .panelOpen, target: target)
        }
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
    private func use(_ clip: Clip, plain: Bool) {
        guard store.copy(clip, plain: plain) else { return }
        guard store.directPaste else { return }
        guard AccessibilityPermission.shared.refresh() else {
            store.notify("已复制。直接粘贴需在设置中开启辅助功能权限")
            return
        }
        guard let target = previousApp, !target.isTerminated else {
            store.notify("已复制，请回到目标应用按 ⌘V")
            return
        }
        hide(animated: false)
        pasteTask?.cancel()
        pasteTask = Task { [weak self] in
            guard let self else { return }
            guard target.activate(options: []) else {
                self.store.notify("已复制，无法激活原应用，请手动按 ⌘V")
                self.show()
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
            self.store.notify("已复制，原应用未就绪或按键尚未松开，请回到原应用按 ⌘V")
            self.show()
        }
    }
    private func setupHotKeys() {
        applyPanelHotKey(store.hotKey, initial: true)
        applyJevHotKey(store.jevTriggerHotKey, initial: true)
        store.$hotKey.dropFirst().sink { [weak self] in self?.applyPanelHotKey($0, initial: false) }.store(in: &observers)
        store.$jevTriggerHotKey.dropFirst().sink { [weak self] in self?.applyJevHotKey($0, initial: false) }.store(in: &observers)
        store.$jevEnabled.dropFirst().sink { [weak self] _ in self?.syncFocusWatcher() }.store(in: &observers)
        store.$jevAutoOnFocus.dropFirst().sink { [weak self] _ in self?.syncFocusWatcher() }.store(in: &observers)
        store.$suggestion.dropFirst().sink { [weak self] _ in self?.suggestionChanged() }.store(in: &observers)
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
            self?.store.requestSuggestion(trigger: .manual)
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

    private func syncFocusWatcher() {
        let wanted = store.jevEnabled && store.jevAutoOnFocus
        guard wanted != focusWatcherRunning else { return }
        focusWatcherRunning = wanted
        guard wanted else { focusWatcher?.stop(); return }
        let watcher = focusWatcher ?? FocusWatcher()
        watcher.onEnteredInput = { [weak self] app in
            self?.store.requestSuggestion(trigger: .focus, target: app)
        }
        focusWatcher = watcher
        watcher.start()
    }
    private func suggestionChanged() {
        updateStatusIcon()
        guard store.suggestion != nil, store.jevEnabled else { return }
        // 面板开着就把推荐作为首张卡片选中，不开浮窗，避免两处同时抢注意力。
        guard !panel.isVisible else {
            store.suggestionFocused = true
            return
        }
        guard store.jevAutoPopover else { return }
        showSuggestionPopover()
    }
    private func showSuggestionPopover() {
        guard let button = statusItem.button, store.suggestion != nil else { return }
        let controller = suggestionPopover ?? SuggestionPopoverController(store: store)
        controller.onPaste = { [weak self] clip in
            guard let self else { return }
            // 浮窗是 transient 的，不会激活 Cliplet，当前最前应用就是目标应用。
            let active = NSWorkspace.shared.frontmostApplication
            if active?.processIdentifier != ProcessInfo.processInfo.processIdentifier { self.previousApp = active }
            self.use(clip, plain: false)
        }
        controller.onOpenPanel = { [weak self] in self?.show() }
        suggestionPopover = controller
        controller.show(relativeTo: button,
                        targetApp: store.suggestion?.targetApp ?? "",
                        retry: { [weak self] in self?.store.requestSuggestion(trigger: .manual) })
    }
    @objc private func showSuggestionFromMenu() {
        hide(animated: false)
        showSuggestionPopover()
    }
    /// 有待处理推荐时，状态栏图标右上角叠一个珊瑚色圆点。
    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let description = store.hasSuggestionSlot ? "Cliplet 剪切板，有 Jev 推荐" : "Cliplet 剪切板"
        guard let base = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: description) else { return }
        guard store.hasSuggestionSlot else {
            button.image = base
            return
        }
        let isDark = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let tinted = base.withSymbolConfiguration(
            NSImage.SymbolConfiguration(paletteColors: [isDark ? .white : .black])) ?? base
        let size = NSSize(width: base.size.width + 5, height: base.size.height + 5)
        let image = NSImage(size: size)
        image.lockFocus()
        tinted.draw(in: NSRect(origin: .zero, size: base.size))
        NSColor(srgbRed: 0.91, green: 0.47, blue: 0.47, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: size.width - 6.5, y: size.height - 6.5, width: 5.5, height: 5.5)).fill()
        image.unlockFocus()
        image.isTemplate = false
        button.image = image
    }

    func applicationWillTerminate(_ notification: Notification) {
        pasteTask?.cancel()
        store.flush()
        focusWatcher?.stop()
        if let panelHotKey { HotKeyCenter.shared.unregister(panelHotKey) }
        if let jevHotKey { HotKeyCenter.shared.unregister(jevHotKey) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }
}

extension Notification.Name {
    static let focusClipSearch = Notification.Name("Cliplet.focusSearch")
    static let previewClip = Notification.Name("Cliplet.preview")
}
