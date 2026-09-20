import AppKit
import Carbon

/// 一个已注册的全局快捷键。
@MainActor
final class GlobalHotKey {
    let shortcut: HotKeyShortcut
    let identifier: UInt32
    fileprivate var reference: EventHotKeyRef?
    var onTrigger: () -> Void

    fileprivate init(shortcut: HotKeyShortcut, identifier: UInt32, onTrigger: @escaping () -> Void) {
        self.shortcut = shortcut
        self.identifier = identifier
        self.onTrigger = onTrigger
    }
}

/// 共享的 Carbon 事件处理器。所有快捷键走同一个 handler，
/// 按 `EventHotKeyID.id` 路由，避免每个快捷键各装一个处理器。
@MainActor
final class HotKeyCenter {
    static let shared = HotKeyCenter()
    private static let signature: OSType = 0x434C5054  // "CLPT"

    private var registered: [UInt32: GlobalHotKey] = [:]
    private var eventHandler: EventHandlerRef?
    private var nextIdentifier: UInt32 = 1

    private init() {}

    /// 注册失败（组合键已被其他应用占用）返回 nil，调用方保留原快捷键。
    func register(_ shortcut: HotKeyShortcut, onTrigger: @escaping () -> Void) -> GlobalHotKey? {
        installHandlerIfNeeded()
        var carbonModifiers: UInt32 = 0
        if shortcut.modifiers & HotKeyShortcut.command != 0 { carbonModifiers |= UInt32(cmdKey) }
        if shortcut.modifiers & HotKeyShortcut.option != 0 { carbonModifiers |= UInt32(optionKey) }
        if shortcut.modifiers & HotKeyShortcut.control != 0 { carbonModifiers |= UInt32(controlKey) }
        if shortcut.modifiers & HotKeyShortcut.shift != 0 { carbonModifiers |= UInt32(shiftKey) }
        let identifier = nextIdentifier
        var candidate: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.keyCode, carbonModifiers,
                                         EventHotKeyID(signature: Self.signature, id: identifier),
                                         GetApplicationEventTarget(), 0, &candidate)
        guard status == noErr, let candidate else { return nil }
        nextIdentifier &+= 1
        let hotKey = GlobalHotKey(shortcut: shortcut, identifier: identifier, onTrigger: onTrigger)
        hotKey.reference = candidate
        registered[identifier] = hotKey
        return hotKey
    }

    func unregister(_ hotKey: GlobalHotKey) {
        if let reference = hotKey.reference { UnregisterEventHotKey(reference) }
        hotKey.reference = nil
        registered.removeValue(forKey: hotKey.identifier)
    }

    fileprivate func trigger(id: UInt32) {
        registered[id]?.onTrigger()
    }

    private func installHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr else { return OSStatus(eventNotHandledErr) }
            let center = Unmanaged<HotKeyCenter>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in center.trigger(id: hotKeyID.id) }
            return noErr
        }, 1, &spec, pointer, &eventHandler)
    }
}
