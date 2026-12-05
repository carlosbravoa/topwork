import AppKit
import Virtualization

/// One window that owns one virtual machine and shows its display.
///
/// `VZVirtualMachineView` has to live in the same process as the `VZVirtualMachine`, so this
/// object is the owner of both. The VM runs on the main queue.
final class VMWindow: NSObject, NSWindowDelegate, VZVirtualMachineDelegate {
    /// How long the guest gets to shut down before it is stopped by force.
    static let shutdownTimeout: TimeInterval = 30

    let window: NSWindow
    /// Called once the VM has stopped for any reason.
    var onStopped: (() -> Void)?

    private let vmView = VZVirtualMachineView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private var vm: VZVirtualMachine?
    private var forceStopTimer: Timer?
    private var stoppedReported = false

    init(title: String) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        super.init()

        window.title = title
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentMinSize = NSSize(width: 640, height: 400)
        window.delegate = self

        vmView.capturesSystemKeys = true
        vmView.automaticallyReconfiguresDisplay = true
        vmView.isHidden = true

        statusLabel.alignment = .center
        statusLabel.font = .systemFont(ofSize: 15)
        statusLabel.textColor = .secondaryLabelColor

        let content = NSView()
        for view in [vmView, statusLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            vmView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            vmView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            vmView.topAnchor.constraint(equalTo: content.topAnchor),
            vmView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            statusLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -80),
        ])
        window.contentView = content
        window.center()
    }

    var isRunning: Bool {
        guard let vm else { return false }
        return vm.state != .stopped && vm.state != .error
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
    }

    func setStatus(_ text: String) {
        statusLabel.stringValue = text
    }

    // MARK: Lifecycle

    func start(with configuration: VZVirtualMachineConfiguration) {
        let vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        self.vm = vm
        vmView.virtualMachine = vm

        setStatus("Starting the virtual machine…")
        vm.start { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                log("VM started")
                self.statusLabel.isHidden = true
                self.vmView.isHidden = false
                self.window.makeFirstResponder(self.vmView)
            case .failure(let error):
                log("VM failed to start: \(error.localizedDescription)")
                self.setStatus("The virtual machine failed to start.\n\(error.localizedDescription)")
                self.reportStopped()
            }
        }
    }

    /// Asks the guest to shut down, and stops it by force if it has not done so in time.
    func requestShutdown() {
        guard let vm, isRunning else {
            reportStopped()
            return
        }
        guard forceStopTimer == nil else { return }

        if vm.state == .paused {
            vm.resume { _ in }
        }
        do {
            try vm.requestStop()
            log("Asked the guest to shut down")
        } catch {
            log("requestStop failed (\(error.localizedDescription)), stopping by force")
            forceStop()
            return
        }
        forceStopTimer = Timer.scheduledTimer(
            withTimeInterval: Self.shutdownTimeout, repeats: false
        ) { [weak self] _ in
            log("Guest did not shut down in \(Int(Self.shutdownTimeout)) s, stopping by force")
            self?.forceStop()
        }
    }

    func forceStop() {
        guard let vm, vm.canStop else {
            reportStopped()
            return
        }
        vm.stop { [weak self] error in
            if let error { log("Forced stop failed: \(error.localizedDescription)") }
            self?.reportStopped()
        }
    }

    func togglePause() {
        guard let vm else { return }
        if vm.canPause {
            vm.pause { result in
                if case .failure(let error) = result { log("Pause failed: \(error.localizedDescription)") }
            }
        } else if vm.canResume {
            vm.resume { result in
                if case .failure(let error) = result { log("Resume failed: \(error.localizedDescription)") }
            }
        }
    }

    var isPaused: Bool { vm?.state == .paused }
    var canTogglePause: Bool { vm.map { $0.canPause || $0.canResume } ?? false }

    private func reportStopped() {
        forceStopTimer?.invalidate()
        forceStopTimer = nil
        guard !stoppedReported else { return }
        stoppedReported = true
        onStopped?()
    }

    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isRunning else { return true }
        requestShutdown()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        reportStopped()
    }

    // MARK: VZVirtualMachineDelegate

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        log("Guest stopped")
        reportStopped()
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        log("VM stopped with error: \(error.localizedDescription)")
        reportStopped()
    }
}
