import AppKit
import SwiftUI

@MainActor
final class PreferencesWindowController: NSWindowController {
    private let store: ClipboardStore
    init(store: ClipboardStore) {
        self.store = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 588, height: 646),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Cliplet 设置"
        window.isReleasedWhenClosed = false
        super.init(window: window)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func centeredOrigin(size: NSSize, visible: NSRect) -> NSPoint {
        NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
    }

    func present(about: Bool, on screen: NSScreen) {
        guard let window else { return }
        window.contentView = NSHostingView(rootView: PreferencesView(store: store, about: about, close: { [weak self] in self?.close() }))
        window.setFrameOrigin(Self.centeredOrigin(size: window.frame.size, visible: screen.visibleFrame))
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

private struct PreferencesView: View {
    @ObservedObject var store: ClipboardStore
    @State var about: Bool
    var close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            PreferencesGlassSwitch(about: $about).padding(.top, 18)
            if about { AboutView() } else { SettingsView(store: store, dismiss: close) }
        }
        .frame(width: 588, height: 646)
        .onExitCommand(perform: close)
    }
}

/// One persistent glass thumb: selection changes its position, never its identity.
private struct PreferencesGlassSwitch: View {
    @Binding var about: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.demoReducedEffects) private var demoReducedEffects
    private var staticEffects: Bool { reduceMotion || demoReducedEffects }

    var body: some View {
        let staticEffects = self.staticEffects
        GlassControls {
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary.opacity(0.5))
                    .overlay(Capsule().strokeBorder(Theme.separator.opacity(0.3), lineWidth: 0.5))
                thumb
                    .frame(width: 104, height: 36)
                    .keyframeAnimator(initialValue: CGSize(width: 1, height: 1), trigger: about) { content, scale in
                        content.scaleEffect(x: staticEffects ? 1 : scale.width, y: staticEffects ? 1 : scale.height)
                    } keyframes: { _ in
                        KeyframeTrack(\.width) {
                            CubicKeyframe(1.10, duration: 0.12)
                            SpringKeyframe(1, duration: 0.28, spring: .smooth)
                        }
                        KeyframeTrack(\.height) {
                            CubicKeyframe(0.95, duration: 0.12)
                            SpringKeyframe(1, duration: 0.28, spring: .smooth)
                        }
                    }
                    .offset(x: about ? 108 : 4)
                    .animation(staticEffects ? nil : .spring(response: 0.36, dampingFraction: 0.78), value: about)
                    .allowsHitTesting(false)
            }.frame(width: 216, height: 44)
        }
        // GlassEffectContainer composites its surfaces above its children.
        // Keep labels outside that container so glass cannot refract or cover them.
        .overlay {
            HStack(spacing: 0) {
                tab("通用", icon: "slider.horizontal.3", value: false)
                tab("关于", icon: "info.circle", value: true)
            }.padding(4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("设置页面")
    }

    @ViewBuilder private var thumb: some View {
        if reduceTransparency || demoReducedEffects {
            Capsule().fill(Theme.card)
                .overlay(Capsule().strokeBorder(Theme.separator, lineWidth: 0.5))
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                Capsule().fill(.clear).glassEffect(.regular.interactive(), in: Capsule())
            } else {
                thumbMaterial
            }
            #else
            thumbMaterial
            #endif
        }
    }

    private var thumbMaterial: some View {
        Capsule().fill(.regularMaterial)
            .overlay(Capsule().strokeBorder(.white.opacity(0.55), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.10), radius: 3, y: 1)
    }

    private func tab(_ title: String, icon: String, value: Bool) -> some View {
        Button { about = value } label: {
            Label(title, systemImage: icon).font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.ink)
                .frame(width: 104, height: 36).contentShape(Capsule())
        }.buttonStyle(.plain)
            .accessibilityAddTraits(about == value ? .isSelected : [])
    }
}

private struct AboutView: View {
    @StateObject private var avatar = AvatarCache()
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0" }
    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 88, height: 88)
            VStack(spacing: 6) {
                Text("Cliplet").font(.system(size: 28, weight: .semibold, design: .rounded))
                Text("版本 \(version)").font(.caption).foregroundStyle(.secondary)
            }
            Text("随手复制，随时取用。\n为 macOS 打造的本地剪切板。").multilineTextAlignment(.center).foregroundStyle(.secondary).lineSpacing(5)
            Divider().frame(width: 260).padding(.vertical, 10)
            Group {
                if let image = avatar.image { Image(nsImage: image).resizable().scaledToFill() }
                else { Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary) }
            }.frame(width: 64, height: 64).clipShape(Circle()).accessibilityLabel("class-undefined 的 GitHub 头像")
            VStack(spacing: 7) {
                Text("class-undefined").font(.headline)
                Link("github.com/class-undefined ↗", destination: URL(string: "https://github.com/class-undefined")!)
            }
            Spacer()
            Text("剪切板内容仅保存在本机").font(.caption).foregroundStyle(.tertiary).padding(.bottom, 24)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).task { await avatar.load() }
    }
}
