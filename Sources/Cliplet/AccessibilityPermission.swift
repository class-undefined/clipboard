import AppKit
import ApplicationServices
import Combine

@MainActor
final class AccessibilityPermission: ObservableObject {
    static let shared = AccessibilityPermission()
    @Published private(set) var isGranted = false
    private var timer: Timer?
    private var activation: AnyCancellable?

    private init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.refresh() }
        }
        activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.refresh() }
    }

    @discardableResult func refresh() -> Bool {
        let granted = AXIsProcessTrusted() && CGPreflightPostEventAccess()
        if granted != isGranted { isGranted = granted }
        return granted
    }

    func request() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if !refresh() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    static func effectiveEnabled(requested: Bool, granted: Bool) -> Bool { requested && granted }
}
