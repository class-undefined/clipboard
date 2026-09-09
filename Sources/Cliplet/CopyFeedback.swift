import AppKit
import Symbols

/// Leave mouse handling with the status button underneath the animated symbol.
final class CopyStatusImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class CopyFeedback {
    // App packaging uses Resources; SwiftPM development runs use the module bundle.
    static let soundURL = Bundle.main.url(forResource: "Copy", withExtension: "aiff")
        ?? Bundle.module.url(forResource: "Copy", withExtension: "aiff")
    private let sound = soundURL.flatMap { NSSound(contentsOf: $0, byReference: true) }
    private weak var symbol: NSImageView?

    init(button: NSStatusBarButton) {
        let symbol = CopyStatusImageView()
        symbol.image = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: "Cliplet 剪切板")
        symbol.translatesAutoresizingMaskIntoConstraints = false
        button.image = nil
        button.setAccessibilityLabel("Cliplet 剪切板")
        button.addSubview(symbol)
        NSLayoutConstraint.activate([
            symbol.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            symbol.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            symbol.widthAnchor.constraint(equalToConstant: 18),
            symbol.heightAnchor.constraint(equalToConstant: 18)
        ])
        self.symbol = symbol
    }

    func play() {
        sound?.stop()
        sound?.volume = CopySoundLevel.currentVolume()
        sound?.play()
        symbol?.removeAllSymbolEffects()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            symbol?.addSymbolEffect(.pulse)
        } else {
            symbol?.addSymbolEffect(.bounce)
        }
    }
}
