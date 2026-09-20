import AppKit
import ApplicationServices

/// 读取目标应用的上下文。窗口标题与焦点信息依赖辅助功能权限；
/// 未授权时只返回应用名与 Bundle ID，其余字段为 nil。
/// AX 调用是同步跨进程读取，统一在主线程使用。
@MainActor
enum AppContextReader {
    /// 可能接收粘贴的可编辑控件角色。
    static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"
    ]

    /// 读取焦点附近文本时向前后各取的字符数。
    static let nearbyWindow = 300
    /// 回退读取整个控件值时最多取多少字符，避免把长文档整份读进内存。
    static let fallbackLimit = 2000

    static func context(for app: NSRunningApplication?, includeFocusDetail: Bool) -> JevRequestBuilder.Context {
        let name = app?.localizedName ?? "未知应用"
        var context = JevRequestBuilder.Context(appName: name, bundleID: app?.bundleIdentifier)
        guard includeFocusDetail, let pid = app?.processIdentifier,
              AccessibilityPermission.shared.isGranted else { return context }
        guard let focused = focusedElement(pid: pid) else { return context }
        context.focusedRole = stringAttribute(focused, kAXRoleAttribute)
        context.windowTitle = focusedWindowTitle(pid: pid)
        context.nearbyText = nearbyText(focused)
        return context
    }

    // MARK: - AX 读取

    static func focusedElement(pid: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let element = value, CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        return (element as! AXUIElement)
    }

    static func focusedWindowTitle(pid: pid_t) -> String? {
        let application = AXUIElementCreateApplication(pid)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let window = windowRef, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return stringAttribute(window as! AXUIElement, kAXTitleAttribute)
    }

    /// 焦点是否落在可编辑的文本控件里。用于「切换到输入状态」的触发判断。
    /// 角色之外再问一次 value 是否可写，覆盖自定义控件。
    static func isEditable(_ element: AXUIElement) -> Bool {
        if let role = stringAttribute(element, kAXRoleAttribute), editableRoles.contains(role) { return true }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    /// 优先按光标位置取前后文，退而取选中文本，最后才截断整个控件值。
    static func nearbyText(_ element: AXUIElement) -> String? {
        if let text = rangedText(element) { return text }
        if let selected = stringAttribute(element, kAXSelectedTextAttribute), !selected.isEmpty { return selected }
        guard let whole = stringAttribute(element, kAXValueAttribute) else { return nil }
        return String(whole.prefix(fallbackLimit))
    }

    private static func rangedText(_ element: AXUIElement) -> String? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeValue = rangeRef, CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range) else { return nil }
        let location = max(0, range.location)
        let length = max(0, range.length)
        let start = max(0, location - nearbyWindow)
        let end = min(location + length + nearbyWindow, start + fallbackLimit)
        guard end > start else { return nil }
        var span = CFRange(location: start, length: end - start)
        guard let spanValue = AXValueCreate(.cfRange, &span) else { return nil }
        var textRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                         spanValue, &textRef) == .success,
              let text = textRef as? String, !text.isEmpty else { return nil }
        return text
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let text = value as? String, !text.isEmpty else { return nil }
        return text
    }
}
