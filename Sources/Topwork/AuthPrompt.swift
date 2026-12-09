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

        let icon = NSImageView(image: NSImage(named: NSImage.cautionName) ?? NSImage())
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let title = NSTextField(labelWithString: "Ubuntu (\(machine)) asks for authentication")
        title.font = .boldSystemFont(ofSize: 13)
        let text = NSTextField(wrappingLabelWithString: message)
        text.preferredMaxLayoutWidth = 330
        let field = NSSecureTextField()
        field.placeholderString = "Password of \(user) in Ubuntu"
        field.target = self
        field.action = #selector(submit(_:))
        field.identifier = NSUserInterfaceItemIdentifier(id)
        let problem = NSTextField(labelWithString: error)
        problem.textColor = .systemRed
        problem.isHidden = error.isEmpty

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        cancel.identifier = NSUserInterfaceItemIdentifier(id)
        let accept = NSButton(title: "Authenticate", target: self, action: #selector(submit(_:)))
        accept.keyEquivalent = "\r"
        accept.identifier = NSUserInterfaceItemIdentifier(id)
        let buttons = NSStackView(views: [NSView(), cancel, accept])
        buttons.orientation = .horizontal

        let column = NSStackView(views: [title, text, field, problem, buttons])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 10
        let row = NSStackView(views: [icon, column])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 14
        row.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 16, right: 18)
        row.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = NSView()
        panel.contentView?.addSubview(row)
        if let content = panel.contentView {
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                row.topAnchor.constraint(equalTo: content.topAnchor),
                row.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                field.widthAnchor.constraint(equalToConstant: 330),
                buttons.widthAnchor.constraint(equalTo: field.widthAnchor),
                icon.widthAnchor.constraint(equalToConstant: 48),
                icon.heightAnchor.constraint(equalToConstant: 48),
            ])
        }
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
