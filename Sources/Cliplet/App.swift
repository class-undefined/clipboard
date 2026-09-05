import AppKit
import SwiftUI
import Carbon
import ApplicationServices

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
    private var statusItem: NSStatusItem!
    private var shortcut: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var keyMonitor: Any?
    private var previousApp: NSRunningApplication?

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
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: ClipboardView(store: store, useClip: { [weak self] clip, plain in
            self?.use(clip, plain: plain)
        }, dismiss: { [weak self] in self?.hide() }))
        registerShortcut()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isKeyWindow, self.panel.attachedSheet == nil else { return event }
            if event.keyCode == 53 { self.hide(); return nil }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains(.command), let char = event.charactersIgnoringModifiers,
               let number = Int(char), (1...9).contains(number), self.store.filtered.count >= number {
                self.use(self.store.filtered[number - 1], plain: flags.contains(.shift))
                return nil
            }
            if flags.contains(.command), event.charactersIgnoringModifiers == "f" {
                NotificationCenter.default.post(name: .focusClipSearch, object: nil)
                return nil
            }
            let editing = (self.panel.firstResponder as? NSTextView)?.isFieldEditor == true
            if event.keyCode == 36, let selected = self.store.selected {
                self.use(selected, plain: flags.contains(.shift)); return nil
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

        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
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
            let open = menu.addItem(withTitle: "打开 Cliplet     ⇧⌘V", action: #selector(toggle), keyEquivalent: "")
            open.target = self
            let pause = menu.addItem(withTitle: store.paused ? "继续记录" : "暂停记录", action: #selector(togglePause), keyEquivalent: "")
            pause.target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: "退出 Cliplet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else { toggle() }
    }
    @objc func toggle() { panel.isVisible ? hide() : show() }
    @objc private func togglePause() { store.paused.toggle() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    private func show(takeFocus: Bool = true) {
        let active = NSWorkspace.shared.frontmostApplication
        if active?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = active }
        let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main!
        let visible = screen.visibleFrame
        let width = min(1440, visible.width - 32)
        panel.setFrame(NSRect(x: visible.midX - width / 2, y: visible.minY + 14, width: width, height: min(478, visible.height - 32)), display: true)
        if takeFocus { panel.makeKeyAndOrderFront(nil) } else { panel.orderFront(nil) }
        store.selectedID = store.filtered.first?.id
    }
    private func hide() { panel.orderOut(nil) }
    func windowDidResignKey(_ notification: Notification) {
        guard panel.attachedSheet == nil else { return }
        hide()
    }
    private func use(_ clip: Clip, plain: Bool) {
        guard store.copy(clip, plain: plain) else { return }
        guard store.directPaste else { return }
        guard AXIsProcessTrusted() else {
            store.notify("已复制。直接粘贴需在设置中开启辅助功能权限")
            return
        }
        guard let target = previousApp, !target.isTerminated else {
            store.notify("已复制，请回到目标应用按 ⌘V")
            return
        }
        hide()
        target.activate(options: [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else { return }
            let source = CGEventSource(stateID: .combinedSessionState)
            let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
            down?.flags = .maskCommand
            up?.flags = .maskCommand
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }
    }
    private func registerShortcut() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in delegate.toggle() }
            return noErr
        }, 1, &spec, pointer, &eventHandler)
        let result = RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(cmdKey | shiftKey), EventHotKeyID(signature: 0x434C5054, id: 1), GetApplicationEventTarget(), 0, &shortcut)
        if result != noErr { store.notify("⇧⌘V 已被占用，可通过菜单栏打开 Cliplet") }
    }
    func applicationWillTerminate(_ notification: Notification) {
        store.flush()
        if let shortcut { UnregisterEventHotKey(shortcut) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }
}

extension Notification.Name {
    static let focusClipSearch = Notification.Name("Cliplet.focusSearch")
    static let previewClip = Notification.Name("Cliplet.preview")
}
