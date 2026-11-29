import AppKit
import Sparkle

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    private let registration = HotKeyRegistration()
    private let formatter = SelectionFormatter()
    private var updater: SPUStandardUpdaterController?
    private var settings: SettingsWindow?
    private var item: NSStatusItem?
    private var feedback: NSPanel?
    private var formatting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let updateKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        if let updateKey, Data(base64Encoded: updateKey)?.count == 32 {
            updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        }

        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.title = "{ }"
        status.button?.toolTip = "UVFormatter"
        status.button?.setAccessibilityLabel("UVFormatter")
        let menu = NSMenu()
        menu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "检查更新…", action: #selector(checkUpdates), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 UVFormatter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = menu
        item = status

        registration.onPress = { [weak self] in self?.format() }
        let saved = UserDefaults.standard.data(forKey: "formatShortcut")
            .flatMap { try? PropertyListDecoder().decode(HotKey.self, from: $0) } ?? .standard
        if registration.register(saved) != noErr {
            showToast("无法注册 \(saved.display)，请在设置中更换快捷键。", kind: .warning)
        }
        if !UserDefaults.standard.bool(forKey: "didOpenSettings") {
            UserDefaults.standard.set(true, forKey: "didOpenSettings")
            showSettings()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) { registration.stop() }

    @objc private func showSettings() {
        if settings == nil {
            let page = SettingsWindow(registration: registration, updaterAvailable: updater != nil,
                                      automaticallyChecks: updater?.updater.automaticallyChecksForUpdates ?? false)
            page.onCheckUpdates = { [weak self] in self?.checkUpdates() }
            page.onToggleUpdates = { [weak self] enabled in
                self?.updater?.updater.automaticallyChecksForUpdates = enabled
            }
            settings = page
        }
        NSApp.activate()
        settings?.showWindow(nil)
    }

    @objc private func checkUpdates() {
        guard let updater else {
            showToast("这个构建没有配置签名更新。", kind: .info)
            return
        }
        NSApp.activate()
        updater.checkForUpdates(nil)
    }

    /// Runs one replacement at a time.
    private func format() {
        guard !formatting else { return }
        feedback?.close()
        feedback = nil
        if let local = settings?.formatSample() {
            display(local)
            return
        }
        formatting = true
        Task {
            let outcome = await formatter.formatSelection()
            formatting = false
            display(outcome)
        }
    }

    private enum ToastKind {
        case info
        case copied
        case warning

        var symbolName: String {
            switch self {
            case .info: return "checkmark.circle.fill"
            case .copied: return "doc.on.clipboard.fill"
            case .warning: return "exclamationmark.triangle.fill"
            }
        }

        var tintColor: NSColor {
            switch self {
            case .info: return .systemGreen
            case .copied: return .controlAccentColor
            case .warning: return .systemOrange
            }
        }
    }

    private func display(_ outcome: SelectionOutcome) {
        switch outcome {
        case .replaced:
            // Keep editing focus and let the visible document confirm success.
            break
        case .unchanged:
            showToast("选区已符合格式。", kind: .info)
        case let .copiedToClipboard(message):
            showToast(message, kind: .copied)
        case let .failure(reason):
            showToast(reason, kind: .warning)
        }
    }

    /// Presents a compact HUD toast near the mouse pointer and dismisses it automatically within 2 seconds.
    private func showToast(_ message: String, kind: ToastKind) {
        feedback?.close()

        let maxTextWidth: CGFloat = 300
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .labelColor
        label.maximumNumberOfLines = 4
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityLabel(message)
        let measured = label.sizeThatFits(NSSize(width: maxTextWidth, height: 140))
        let textWidth = max(60, min(maxTextWidth, ceil(measured.width)))
        label.preferredMaxLayoutWidth = textWidth

        let iconView = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        iconView.contentTintColor = kind.tintColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
        ])

        let stack = NSStackView(views: [iconView, label])
        stack.orientation = .horizontal
        stack.alignment = .firstBaseline
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        effect.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            label.widthAnchor.constraint(equalToConstant: textWidth),
        ])
        effect.layoutSubtreeIfNeeded()
        let size = effect.fittingSize

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.transient, .canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = effect

        let mouse = NSEvent.mouseLocation
        if let frame = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame {
            panel.setFrameTopLeftPoint(ToastPosition.topLeft(forMouse: mouse, panelSize: size, in: frame))
        }
        panel.orderFrontRegardless()
        feedback = panel

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self, weak panel] in
            guard let panel, self?.feedback === panel else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.2
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak panel] in
                Task { @MainActor in
                    guard let panel, self?.feedback === panel else { return }
                    panel.close()
                    self?.feedback = nil
                }
            })
        }
    }
}
