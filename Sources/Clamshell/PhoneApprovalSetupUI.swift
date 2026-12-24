import AppKit

// "Set Up Phone Approval…" in the Devices menu: the Pushover application token
// and user key, kept in the Keychain, and the web address the approve links
// use. A small hand-laid NSStackView like the Diagnostics window. A saved key
// is never shown, only whether it is saved.

final class PhoneApprovalSetupWindowController: NSWindowController, NSWindowDelegate {
    private let appToken = NSSecureTextField()
    private let userKey = NSSecureTextField()
    private let address = NSTextField()
    private let appTokenLabel = NSTextField(labelWithString: "")
    private let userKeyLabel = NSTextField(labelWithString: "")
    private let switchNote = NSTextField(wrappingLabelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 380),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Set Up Phone Approval"
        window.isReleasedWhenClosed = false // reopened from the menu after Close
        window.center()
        super.init(window: window)
        window.delegate = self
        buildContent()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func buildContent() {
        let intro = NSTextField(wrappingLabelWithString:
            "When a new device waits, Clamshell sends a Pushover notification with a link to approve it. " +
            "The two keys are kept in the Keychain. Leave a key empty to keep the saved one.")
        appToken.placeholderString = "Application token, 30 letters and digits"
        userKey.placeholderString = "User key, 30 letters and digits"
        address.placeholderString = "https://mac.example.com"
        let addressLabel = NSTextField(labelWithString: "Web address (https://host or https://host:port, no path)")

        let saveButton = NSButton(title: "Save", target: self, action: #selector(saveSettings))
        saveButton.keyEquivalent = "\r"
        let closeButton = NSButton(title: "Close", target: self, action: #selector(closeWindow))
        closeButton.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [closeButton, saveButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [intro, appTokenLabel, appToken, userKeyLabel, userKey,
                                        addressLabel, address, switchNote, message, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(14, after: intro)
        stack.setCustomSpacing(14, after: address)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ] + [intro, appToken, userKey, address, switchNote, message].map { $0.widthAnchor.constraint(equalToConstant: 428) })
        window?.contentView = content
    }

    override func showWindow(_ sender: Any?) {
        address.stringValue = UserDefaults.standard.string(forKey: PhoneApprovalConfig.baseURLKey) ?? ""
        message.stringValue = ""
        showState()
        super.showWindow(sender)
    }

    /// Whether each key is saved (asked without reading it) and the switch.
    private func showState() {
        let keychain = KeychainSecretStore(), service = PhoneApprovalConfig.service()
        func saved(_ account: String) -> String { keychain.has(service: service, account: account) ? "saved" : "not set" }
        appTokenLabel.stringValue = "Application token: \(saved(PhoneApprovalConfig.appTokenAccount))"
        userKeyLabel.stringValue = "User key: \(saved(PhoneApprovalConfig.userKeyAccount))"
        switchNote.stringValue = PhoneApprovalConfig.isEnabled()
            ? "Phone approval is on."
            : "Phone approval is off. Turn on “Approve New Devices from a Phone (Pushover)” in the Devices menu."
    }

    @objc private func saveSettings() {
        switch PhoneApprovalSetup.change(appToken: appToken.stringValue, userKey: userKey.stringValue,
                                         baseURL: address.stringValue) {
        case .failure(let problem):
            show(problem.description, error: true)
        case .success(let change):
            clearKeys() // what was typed leaves the window either way
            if PhoneApprovalSetup.apply(change) {
                clog("DEVICES: phone approval set up on this Mac: \(change)")
                show("Saved.", error: false)
            } else {
                show("Could not save to the Keychain. The reason is in ~/Library/Logs/Clamshell.log.", error: true)
            }
            showState()
        }
    }

    private func show(_ text: String, error: Bool) {
        message.stringValue = text
        message.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func clearKeys() {
        appToken.stringValue = ""
        userKey.stringValue = ""
    }

    @objc private func closeWindow() { close() }

    /// The window is kept for the next time, so the keys must not stay in it.
    func windowWillClose(_ notification: Notification) { clearKeys() }
}
