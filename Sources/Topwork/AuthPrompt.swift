import AppKit

/// The dialogue for an authorisation request of a Linux program (polkit), on the Mac.
///
/// Ubuntu's own dialogue belongs to the desktop session. For programs in Mac windows the
/// guest's agent (guest/programs/programs-auth.py) sends the request to this process, and
/// the password typed here is returned to it. The password is checked in Ubuntu; it is
/// kept nowhere on the Mac.
final class AuthPrompt: NSObject, NSWindowDelegate {
    private struct Open {
        let panel: NSPanel
        let field: NSSecureTextField
    }

    private var open: [String: Open] = [:]
    private let machine: String
    /// Called with the request's identifier and the password, or nil when cancelled.
    var onAnswer: ((String, String?) -> Void)?

    init(machine: String) {
        self.machine = machine
    }

    var isShowing: Bool { !open.isEmpty }

    func show(id: String, message: String, user: String, error: String) {
        close(id: id)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 10),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Authentication Required"
        panel.isReleasedWhenClosed = false
        panel.level = .modalPanel
        panel.hidesOnDeactivate = false
        panel.identifier = NSUserInterfaceItemIdentifier(id)
        panel.delegate = self

        // The layout of a macOS password request: the icon of the app on the left; title,
        // explanation and password field in a column; the buttons at the bottom right.
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        let title = NSTextField(wrappingLabelWithString: "Ubuntu on “\(machine)” requires authentication")
        title.font = .boldSystemFont(ofSize: 13)
        let text = NSTextField(wrappingLabelWithString: message)
        text.font = .systemFont(ofSize: 11)
        text.textColor = .secondaryLabelColor
        let label = NSTextField(labelWithString: "Password of \(user):")
        label.alignment = .right
        let field = NSSecureTextField()
        field.target = self
        field.action = #selector(submit(_:))
        field.identifier = NSUserInterfaceItemIdentifier(id)
        let problem = NSTextField(wrappingLabelWithString: error)
        problem.font = .systemFont(ofSize: 11)
        problem.textColor = .systemRed
        problem.isHidden = error.isEmpty

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        cancel.identifier = NSUserInterfaceItemIdentifier(id)
        let accept = NSButton(title: "Authenticate", target: self, action: #selector(submit(_:)))
        accept.keyEquivalent = "\r"
        accept.identifier = NSUserInterfaceItemIdentifier(id)

        let content = NSView()
        panel.contentView = content
        for view in [icon, title, text, label, field, problem, cancel, accept] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let margin: CGFloat = 20
        // The last row above the buttons: the field, or the message of a refused password.
        let above = error.isEmpty ? field : problem
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 460),
            icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            icon.topAnchor.constraint(equalTo: content.topAnchor, constant: margin),
            icon.widthAnchor.constraint(equalToConstant: 64),
            icon.heightAnchor.constraint(equalToConstant: 64),

            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 16),
            title.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: margin),
            text.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            text.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),

            label.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            label.firstBaselineAnchor.constraint(equalTo: field.firstBaselineAnchor),
            field.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            field.topAnchor.constraint(equalTo: text.bottomAnchor, constant: 16),
            field.topAnchor.constraint(greaterThanOrEqualTo: icon.bottomAnchor, constant: -22),
            problem.leadingAnchor.constraint(equalTo: field.leadingAnchor),
            problem.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            problem.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 6),

            accept.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            accept.topAnchor.constraint(equalTo: above.bottomAnchor, constant: 20),
            accept.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -margin),
            accept.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),
            cancel.trailingAnchor.constraint(equalTo: accept.leadingAnchor, constant: -10),
            cancel.firstBaselineAnchor.constraint(equalTo: accept.firstBaselineAnchor),
            cancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 84),
        ])
        content.layoutSubtreeIfNeeded()
        panel.setContentSize(content.fittingSize)
        open[id] = Open(panel: panel, field: field)
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    /// The guest reports the end of a request: accepted, refused for good, or withdrawn.
    func close(id: String) {
        guard let entry = open.removeValue(forKey: id) else { return }
        entry.panel.delegate = nil
        entry.panel.close()
    }

    func closeAll() {
        for id in Array(open.keys) { close(id: id) }
    }

    /// Test aid: answers the dialogue on screen as if the password had been typed.
    func answerOpenDialogue(with password: String?) {
        guard let id = open.keys.first else { return }
        finish(id, password)
    }

    @objc private func submit(_ sender: NSControl) {
        guard let id = sender.identifier?.rawValue, let entry = open[id] else { return }
        finish(id, entry.field.stringValue)
    }

    @objc private func cancel(_ sender: NSControl) {
        guard let id = sender.identifier?.rawValue else { return }
        finish(id, nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let id = (notification.object as? NSPanel)?.identifier?.rawValue, open[id] != nil else { return }
        finish(id, nil)
    }

    private func finish(_ id: String, _ password: String?) {
        guard let entry = open[id] else { return }
        // The dialogue stays until the guest reports the result; a wrong password brings
        // a new request with the same identifier.
        entry.field.isEnabled = false
        if password == nil { close(id: id) }
        onAnswer?(id, password)
    }
}
