import AppKit
import ServiceManagement

/// First-run setup: the two things macOS makes you do by hand, ticked off live as you do them.
/// Only shown while something is missing; the window and its timer are gone once it closes.
@MainActor
final class WelcomeWindowController: NSObject, NSWindowDelegate {
    /// One setup step: a number that turns into a green check, an explanation and up to two buttons.
    private struct Step {
        let icon = NSImageView()
        let title: NSTextField
        let detail = NSTextField(wrappingLabelWithString: "")
        let buttons: NSStackView
        let number: Int

        func update(done: Bool, _ text: String) {
            icon.image = NSImage(systemSymbolName: done ? "checkmark.circle.fill" : "\(number).circle", accessibilityDescription: done ? "Done" : "To do")
            icon.contentTintColor = done ? .systemGreen : .controlAccentColor
            detail.stringValue = text
            buttons.isHidden = done
        }
    }

    var onClose: (() -> Void)?
    private let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
    private let hasPermission: () -> Bool
    private let blockedModes: () -> [CaptureMode]
    private let openSettings: () -> Void
    private var timer: Timer?
    private var asked = false
    private let subtitle = NSTextField(wrappingLabelWithString: "")
    private let allow = NSButton(title: "Allow…", target: nil, action: nil)
    private let keyboard = NSButton(title: "Open Keyboard Settings", target: nil, action: nil)
    private let restart = NSButton(title: "Restart Snap", target: nil, action: nil)
    private let login = NSButton(checkboxWithTitle: "Open Snap when I log in", target: nil, action: nil)
    private let finish = NSButton(title: "Later", target: nil, action: nil)
    private let keyLabels = CaptureMode.allCases.map { _ in NSTextField(labelWithString: "") }
    private var permission: Step!
    private var shortcuts: Step!

    init(hasPermission: @escaping () -> Bool, blockedModes: @escaping () -> [CaptureMode], openSettings: @escaping () -> Void) {
        self.hasPermission = hasPermission
        self.blockedModes = blockedModes
        self.openSettings = openSettings
        super.init()
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.level = .floating // stays readable next to System Settings
        window.delegate = self
        build()
        update()
        window.center()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        guard timer == nil else { return }
        // macOS doesn't tell us when these settings change, so look once a second while the window is open.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    func close() { window.close() }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        Settings.onboarded = true
        onClose?()
    }

    private func update() {
        let allowed = hasPermission(), blocked = blockedModes()
        permission.update(done: allowed, allowed ? "Snap can see your screen when you take a screenshot."
            : asked ? "Turn on Snap in the list, then choose Quit & Reopen. This window comes back by itself."
            : "macOS asks this for every screenshot app. Snap only looks when you press a shortcut, and your screenshots stay on your Mac.")
        shortcuts.update(done: blocked.isEmpty, blocked.isEmpty ? "Your shortcuts work. Change them any time in Settings."
            : "macOS still uses \(blocked.map { Settings.shortcut($0).label }.joined(separator: ", ")) itself. Under Keyboard Shortcuts → Screenshots, untick the ones with these keys.")
        for mode in CaptureMode.allCases { keyLabels[mode.rawValue].stringValue = Settings.shortcut(mode).label }
        let ready = allowed && blocked.isEmpty
        subtitle.stringValue = ready ? "You're all set. Press \(Settings.shortcut(.area).label) and drag an area or click a window to try it."
            : allowed || blocked.isEmpty ? "One more thing and you're ready to go." : "Two quick things and you're ready to go."
        finish.title = ready ? "Done" : "Later"
        // Return, and the blue highlight, go to the next thing to do.
        allow.keyEquivalent = allowed ? "" : "\r"
        keyboard.keyEquivalent = allowed && !blocked.isEmpty ? "\r" : ""
        finish.keyEquivalent = ready ? "\r" : ""
        resize()
    }

    /// Fit the window to the text, keeping its top edge in place.
    private func resize() {
        guard let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content.fittingSize)).size
        guard size != window.frame.size else { return }
        window.setFrame(NSRect(x: window.frame.minX, y: window.frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    // MARK: Actions

    @objc private func allowClicked() {
        CGRequestScreenCaptureAccess() // adds Snap to the list; the first time macOS shows its own prompt
        if asked { openSystemSettings("com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture") }
        asked = true
        allow.title = "Open Settings"
        restart.isHidden = false // for whoever chose "Later" in macOS's Quit & Reopen prompt
        update()
    }

    @objc private func keyboardClicked() { openSystemSettings("com.apple.Keyboard-Settings.extension?Shortcuts") }
    @objc private func othersClicked() { openSettings() }
    @objc private func restartClicked() { try? Updater.relaunch() }
    @objc private func finishClicked() { close() }

    @objc private func loginClicked() {
        do {
            if login.state == .on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSAlert(error: error).beginSheetModal(for: window)
        }
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    /// Opens a System Settings pane and moves this window aside, so it doesn't cover the switches.
    private func openSystemSettings(_ pane: String) {
        if let area = window.screen?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: area.maxX - window.frame.width - 20, y: area.maxY - window.frame.height - 20))
        }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:\(pane)")!)
    }

    // MARK: Layout

    private func build() {
        let width: CGFloat = 400
        func button(_ button: NSButton, _ action: Selector) -> NSButton {
            button.target = self
            button.action = action
            return button
        }
        func step(_ number: Int, _ title: String, _ buttons: [NSButton]) -> Step {
            let step = Step(title: NSTextField(labelWithString: title), buttons: NSStackView(views: buttons), number: number)
            step.icon.symbolConfiguration = .init(pointSize: 22, weight: .regular)
            step.title.font = .systemFont(ofSize: 13, weight: .semibold)
            step.detail.textColor = .secondaryLabelColor
            step.detail.preferredMaxLayoutWidth = width - 38
            return step
        }
        func row(_ step: Step) -> NSStackView {
            let text = NSStackView(views: [step.title, step.detail, step.buttons])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 4
            text.setCustomSpacing(8, after: step.detail)
            step.icon.widthAnchor.constraint(equalToConstant: 28).isActive = true
            let row = NSStackView(views: [step.icon, text])
            row.alignment = .top
            row.spacing = 10
            return row
        }
        restart.isHidden = true
        permission = step(1, "Allow screen recording", [button(allow, #selector(allowClicked)), button(restart, #selector(restartClicked))])
        shortcuts = step(2, "Free up the shortcuts", [
            button(keyboard, #selector(keyboardClicked)),
            button(NSButton(title: "Use Other Shortcuts…", target: nil, action: nil), #selector(othersClicked)),
        ])
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.widthAnchor.constraint(equalToConstant: 72).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 72).isActive = true
        let title = NSTextField(labelWithString: "Welcome to Snap")
        title.font = .systemFont(ofSize: 22, weight: .bold)
        subtitle.alignment = .center
        subtitle.preferredMaxLayoutWidth = width
        let header = NSStackView(views: [icon, title, subtitle])
        header.orientation = .vertical
        header.spacing = 6

        // What the shortcuts do, and where Snap lives once this window is gone.
        let keys = NSGridView(views: CaptureMode.allCases.map { mode in
            keyLabels[mode.rawValue].font = .systemFont(ofSize: 13, weight: .semibold)
            return [keyLabels[mode.rawValue], NSTextField(labelWithString: ["Drag an area, or click a window", "Capture the whole screen", "Drag an area or click a window to copy its text"][mode.rawValue])]
        })
        keys.rowSpacing = 4
        keys.setContentHuggingPriority(.required, for: .horizontal)
        keys.columnSpacing = 12
        let menuBar = NSStackView(views: [NSImageView(image: Icons.menuBar), NSTextField(labelWithString: "Snap lives in the menu bar, at the top of your screen.")])
        for case let field as NSTextField in menuBar.views { field.textColor = .secondaryLabelColor }

        let footer = NSStackView(views: [button(login, #selector(loginClicked)), NSView(), button(finish, #selector(finishClicked))])
        let line = NSBox()
        line.boxType = .separator
        let stack = NSStackView(views: [header, row(permission), row(shortcuts), line, keys, menuBar, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.setCustomSpacing(24, after: header)
        stack.setCustomSpacing(12, after: keys)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: width),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            line.widthAnchor.constraint(equalTo: stack.widthAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 36),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -32),
        ])
        window.contentView = content
    }
}
