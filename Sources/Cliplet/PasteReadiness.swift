import AppKit

enum PasteReadiness {
    static func canSend(target: pid_t, frontmost: pid_t?, terminated: Bool, modifiers: CGEventFlags) -> Bool {
        let held: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate]
        return !terminated && frontmost == target && modifiers.intersection(held).isEmpty
    }
}
