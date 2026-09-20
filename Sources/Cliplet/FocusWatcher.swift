import AppKit
import ApplicationServices

/// 监听「切换到某个应用并进入输入状态」，用于自动触发 Jev 判断。
///
/// 只在前台应用内监听焦点变化：切换应用装一次 AXObserver，
/// 焦点落到可编辑文本控件后 debounce 再回调，避免每次点击都发请求。
@MainActor
final class FocusWatcher {
    /// 判定为「进入输入状态」时回调，参数是当时的运行中应用。
    var onEnteredInput: ((NSRunningApplication) -> Void)?

    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var activationObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private var pending: Task<Void, Never>?
    private let debounce: Duration

    init(debounce: Duration = .milliseconds(600)) {
        self.debounce = debounce
    }

    deinit {
        pending?.cancel()
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        if let terminationObserver { NSWorkspace.shared.notificationCenter.removeObserver(terminationObserver) }
    }

    func start() {
        guard activationObserver == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        activationObserver = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.attach(to: app) }
        }
        terminationObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                 object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.detachIfObserving(app.processIdentifier) }
        }
        if let frontmost = NSWorkspace.shared.frontmostApplication { attach(to: frontmost) }
    }

    func stop() {
        pending?.cancel()
        pending = nil
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
        observedPID = nil
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        if let terminationObserver { NSWorkspace.shared.notificationCenter.removeObserver(terminationObserver) }
        activationObserver = nil
        terminationObserver = nil
    }

    private func detachIfObserving(_ pid: pid_t) {
        guard observedPID == pid else { return }
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
        observedPID = nil
    }

    private func attach(to app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        guard pid != observedPID else { return }
        detachIfObserving(observedPID ?? 0)
        var created: AXObserver?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<FocusWatcher>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in watcher.scheduleCheck() }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return }
        let application = AXUIElementCreateApplication(pid)
        AXObserverAddNotification(created, application, kAXFocusedUIElementChangedNotification as CFString, refcon)
        AXObserverAddNotification(created, application, kAXFocusedWindowChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        observer = created
        observedPID = pid
        // 切换应用时焦点可能已经在输入框里，先探一次。
        scheduleCheck()
    }

    private func scheduleCheck() {
        pending?.cancel()
        pending = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.debounce)
            guard !Task.isCancelled else { return }
            self.check()
        }
    }

    private func check() {
        guard let pid = observedPID,
              let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier == pid else { return }
        guard AccessibilityPermission.shared.isGranted,
              let focused = AppContextReader.focusedElement(pid: pid),
              AppContextReader.isEditable(focused) else { return }
        onEnteredInput?(frontmost)
    }
}
