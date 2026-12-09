import AppKit
import Virtualization

/// One window that owns one virtual machine and shows its display.
///
/// `VZVirtualMachineView` has to live in the same process as the `VZVirtualMachine`, so this
/// object is the owner of both. The VM runs on the main queue.
final class VMWindow: NSObject, NSWindowDelegate, NSDraggingDestination, VZVirtualMachineDelegate {
    /// How long the guest gets to shut down before it is stopped by force.
    static let shutdownTimeout: TimeInterval = 90
    /// How long the virtual machine has to stop by itself after the guest's power-off notice.
    static let stopAfterHalting: TimeInterval = 4
    /// How long before the guest is told to shut down whatever its programs say.
    static let insistAfter: TimeInterval = 20

    let window: NSWindow
    /// Called once the VM has stopped for any reason.
    var onStopped: (() -> Void)?

    private let vmView = VZVirtualMachineView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    /// Shown over the black display while Ubuntu starts its login screen or desktop.
    private let startingView = NSStackView()
    private var startingTimeout: Timer?
    private var startingChecked = Date.distantPast
    private var vm: VZVirtualMachine?
    /// USB pass-through of the running machine (`USBPassthrough`, macOS 27 with the entitlement).
    private(set) var usb: AnyObject?
    private var forceStopTimer: Timer?
    private var insistTimer: Timer?
    private var retina = true
    /// True while the VM is paused because the Mac is asleep, not because the user paused it.
    private var pausedForSleep = false
    private var resizeDebounce: Timer?
    /// The app's own GPU device and the view that shows it, when that is the display.
    private var customGPU: AnyObject?
    private var customDisplayLayers: AnyObject?
    private var customFrameView: NSView?
    private var customResizeDebounce: Timer?
    let guestChannel = GuestChannel()
    /// Called once the VM has started.
    var onStart: ((VZVirtualMachine) -> Void)?
    /// Called with the files that were dropped on the window.
    var onDrop: (([URL]) -> Void)?
    private var stoppedReported = false
    private var pointerMonitor: Any?

    init(title: String) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        super.init()

        window.title = title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentMinSize = NSSize(width: 640, height: 400)
        window.delegate = self
        // Files dropped on the window go to Ubuntu. The window passes the drag to its delegate.
        window.registerForDraggedTypes([.fileURL])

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

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self, selector: #selector(hostWillSleep(_:)),
            name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(
            self, selector: #selector(hostDidWake(_:)),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    // MARK: Host sleep

    // A guest left running while the Mac sleeps keeps getting scheduled during the short
    // background wakes. After one night of that the guest hung (see NOTES.md). So the VM is
    // paused for the whole sleep and resumed when the Mac wakes for the user.

    @objc private func hostWillSleep(_ notification: Notification) {
        guard let vm, vm.canPause else { return }
        pausedForSleep = true
        vm.pause { result in
            switch result {
            case .success: log("Host is going to sleep: VM paused")
            case .failure(let error): log("Pause before sleep failed: \(error.localizedDescription)")
            }
        }
    }

    @objc private func hostDidWake(_ notification: Notification) {
        guard pausedForSleep, let vm else { return }
        pausedForSleep = false
        guard vm.canResume else { return }
        vm.resume { [self] result in
            switch result {
            case .success:
                log("Host woke up: VM resumed")
                self.guestChannel.sendTime()
            case .failure(let error): log("Resume after wake failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Prototype GPU

    /// Shows the frames of the app's own GPU device in this window. The framework's view stays
    /// underneath and keeps the events, because it is the only way to send keyboard and
    /// pointer events to the guest.
    @available(macOS 27.0, *)
    func showFrames(from gpu: CustomGPU) {
        guard let content = window.contentView else { return }
        let frameView = PassThroughView()
        frameView.wantsLayer = true
        frameView.layer?.backgroundColor = NSColor.black.cgColor
        frameView.layer?.contentsGravity = .resizeAspect
        frameView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(frameView, positioned: .above, relativeTo: vmView)
        NSLayoutConstraint.activate([
            frameView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            frameView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            frameView.topAnchor.constraint(equalTo: content.topAnchor),
            frameView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        customGPU = gpu
        customFrameView = frameView
        frameView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(customViewFrameChanged(_:)),
            name: NSView.frameDidChangeNotification, object: frameView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(customViewFrameChanged(_:)),
            name: NSWindow.didChangeBackingPropertiesNotification, object: window)
        // Hidden until the guest's desktop draws on this device. Before that, and during the
        // whole first boot, the framework's display underneath has the console.
        frameView.isHidden = true
        gpu.onGuestActive = { [weak frameView] in frameView?.isHidden = false }
        let layers = GuestDisplayLayers(view: frameView)
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: "Starting the Ubuntu desktop…")
        label.font = .systemFont(ofSize: 15)
        label.textColor = NSColor(white: 0.75, alpha: 1)
        startingView.orientation = .vertical
        startingView.spacing = 14
        startingView.addArrangedSubview(spinner)
        startingView.addArrangedSubview(label)
        startingView.translatesAutoresizingMaskIntoConstraints = false
        startingView.isHidden = true
        content.addSubview(startingView, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            startingView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            startingView.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        customDisplayLayers = layers
        gpu.onFrame = { layers.show($0, width: $1, height: $2) }
        gpu.onPointer = { layers.showPointer($0, x: $1, y: $2) }
        installPointerCorrection()
    }

    // MARK: Pointer position

    /// Pointer events of the desktop window, moved to where the framework's view expects
    /// them.
    ///
    /// The framework's view maps the pointer onto its own display, which it fits into the
    /// view with the proportions it started with. The guest does not use that display: its desktop is
    /// on the app's GPU device and fills the view. After a resize to other proportions the
    /// two differed, and Ubuntu's pointer was drawn away from the Mac's. The event is
    /// replaced by one at the place inside the fitted rectangle that stands for the same
    /// fraction of the view.
    func installPointerCorrection() {
        guard pointerMonitor == nil else { return }
        let kinds: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
            .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        ]
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: kinds) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return self.correctedForFrameworkDisplay(event)
        }
    }

    private func correctedForFrameworkDisplay(_ event: NSEvent) -> NSEvent {
        guard let frames = customFrameView, !frames.isHidden else { return event }
        // The size the framework display was configured with. The guest ignores that display
        // (`video=Virtual-1:d`) and never takes up a later size, so the proportions of the
        // first one stay in force (measured: the size the framework reports follows the
        // view, the mapping does not).
        let display = NSSize(
            width: VMConfig.initialDisplaySize.width, height: VMConfig.initialDisplaySize.height)
        let bounds = vmView.bounds
        let place = vmView.convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0, bounds.contains(place) else { return event }
        let scale = min(bounds.width / display.width, bounds.height / display.height)
        let fitted = NSSize(width: display.width * scale, height: display.height * scale)
        let moved = NSPoint(
            x: (bounds.width - fitted.width) / 2 + place.x / bounds.width * fitted.width,
            y: (bounds.height - fitted.height) / 2 + place.y / bounds.height * fitted.height)
        guard abs(moved.x - place.x) > 0.25 || abs(moved.y - place.y) > 0.25 else { return event }
        let isMove = event.type == .mouseMoved
        return NSEvent.mouseEvent(
            with: event.type, location: vmView.convert(moved, to: nil), modifierFlags: event.modifierFlags,
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
            eventNumber: isMove ? 0 : event.eventNumber, clickCount: isMove ? 0 : event.clickCount,
            pressure: isMove ? 0 : event.pressure) ?? event
    }

    /// Test aid: a click at a place in the view, given as fractions from the top left, sent
    /// as the events of a real click are: through the application, so that the pointer
    /// correction applies.
    func testClick(_ x: Double, _ y: Double) {
        let bounds = vmView.bounds
        let inView = NSPoint(
            x: bounds.width * x, y: vmView.isFlipped ? bounds.height * y : bounds.height * (1 - y))
        let location = vmView.convert(inView, to: nil)
        for (kind, delay) in [(NSEvent.EventType.mouseMoved, 0.0), (.leftMouseDown, 0.3), (.leftMouseUp, 0.4)] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, let event = NSEvent.mouseEvent(
                    with: kind, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: self.window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: kind == .mouseMoved ? 0 : 1,
                    pressure: kind == .leftMouseDown ? 1 : 0)
                else { return }
                let corrected = self.correctedForFrameworkDisplay(event)
                switch kind {
                case .leftMouseDown: self.vmView.mouseDown(with: corrected)
                case .leftMouseUp: self.vmView.mouseUp(with: corrected)
                default: self.vmView.mouseMoved(with: corrected)
                }
            }
        }
        log("Click test: \(x),\(y) of the view \(bounds.size)")
    }

    /// Test aid: a pointer movement to a place in the view, given as fractions from the top
    /// left, as if the mouse had moved there. The place the guest then draws its pointer
    /// at is logged.
    func testPointer(_ x: Double, _ y: Double) {
        let bounds = vmView.bounds
        let inView = NSPoint(
            x: bounds.width * x, y: vmView.isFlipped ? bounds.height * y : bounds.height * (1 - y))
        let location = vmView.convert(inView, to: nil)
        guard let event = NSEvent.mouseEvent(
            with: .mouseMoved, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
        else { return }
        vmView.mouseMoved(with: correctedForFrameworkDisplay(event))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            var guest = "no custom display"
            if #available(macOS 27.0, *), let layers = self?.customDisplayLayers as? GuestDisplayLayers {
                guest = layers.pointerDescription
            }
            let display = self?.vm?.graphicsDevices.first?.displays.first?.sizeInPixels ?? .zero
            log("Pointer test: asked for \(x),\(y) of the view \(bounds.size); \(guest); framework display \(display)")
        }
    }

    /// The custom display as AppKit draws it, pointer layer included. A debugging aid for
    /// when the screen cannot be looked at.
    func saveCustomViewPicture(to url: URL) -> Bool {
        guard let view = customFrameView, !view.isHidden,
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }

    @objc private func customViewFrameChanged(_ notification: Notification) {
        if #available(macOS 27.0, *) { (customDisplayLayers as? GuestDisplayLayers)?.layout() }
        // A live resize sends a stream of changes. Tell the guest once it settles.
        customResizeDebounce?.invalidate()
        customResizeDebounce = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) {
            [weak self] _ in self?.matchCustomDisplayToView()
        }
    }

    /// The size of the app's own display: the view in pixels with `retina`, in points without.
    @available(macOS 27.0, *)
    func customDisplaySize() -> (width: Int, height: Int)? {
        guard let view = customFrameView else { return nil }
        let size = retina ? view.convertToBacking(view.bounds).size : view.bounds.size
        // Even numbers, and never smaller than a usable desktop.
        let width = max(640, Int(size.width) & ~1)
        let height = max(400, Int(size.height) & ~1)
        return (width, height)
    }

    private func matchCustomDisplayToView() {
        guard #available(macOS 27.0, *), let gpu = customGPU as? CustomGPU,
            let size = customDisplaySize()
        else { return }
        gpu.setDisplaySize(width: size.width, height: size.height)
    }

    var isRunning: Bool {
        guard let vm else { return false }
        return vm.state != .stopped && vm.state != .error
    }

    var isOnScreen: Bool { window.isVisible }

    func show() {
        window.makeKeyAndOrderFront(nil)
    }

    /// Puts the window away; the machine keeps running.
    func hide() {
        window.orderOut(nil)
    }

    /// Shows the notice "Starting the Ubuntu desktop…" while the display of Ubuntu is black:
    /// after the start of the virtual machine and after the login screen was started for
    /// a desktop window that was hidden. The notice ends with the first frame that has
    /// content, or after three minutes.
    func awaitDesktop() {
        guard #available(macOS 27.0, *), let layers = customDisplayLayers as? GuestDisplayLayers,
            isRunning, layers.isBlank
        else { return }
        if startingView.isHidden { log("Desktop window: the display is black, showing the starting notice") }
        startingView.isHidden = false
        layers.onShown = { [weak self, weak layers] in
            // A grid of points is read at most five times a second.
            guard let self, let layers, Date().timeIntervalSince(self.startingChecked) > 0.2 else { return }
            self.startingChecked = Date()
            if !layers.isBlank { self.endAwaitingDesktop() }
        }
        startingTimeout?.invalidate()
        startingTimeout = Timer.scheduledTimer(withTimeInterval: 180, repeats: false) { [weak self] _ in
            self?.endAwaitingDesktop()
        }
    }

    private func endAwaitingDesktop() {
        startingTimeout?.invalidate()
        startingTimeout = nil
        if !startingView.isHidden { log("Desktop window: starting notice ended") }
        startingView.isHidden = true
        if #available(macOS 27.0, *) { (customDisplayLayers as? GuestDisplayLayers)?.onShown = nil }
    }

    func setStatus(_ text: String) {
        statusLabel.stringValue = text
    }

    // MARK: Lifecycle

    /// - Parameter retina: when false, the guest display is sized in points and stretched by the
    ///   view, instead of following the window's backing pixels.
    func start(with configuration: VZVirtualMachineConfiguration, retina: Bool = true) {
        self.retina = retina
        matchCustomDisplayToView()
        vmView.automaticallyReconfiguresDisplay = retina
        if !retina {
            vmView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(viewFrameChanged(_:)),
                name: NSView.frameDidChangeNotification, object: vmView)
        }

        let vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        self.vm = vm
        vmView.virtualMachine = vm
        if #available(macOS 27.0, *), !vm.usbControllers.isEmpty {
            let passthrough = USBPassthrough(vm: vm)
            usb = passthrough
            // From the start, not from the first use of the menu: macOS offers a device to
            // the apps that listen when it is connected. Only as an application in the
            // Dock; without the desktop, Show Desktop registers (see `restart`).
            if NSApp.activationPolicy() == .regular { passthrough.start() }
        }

        setStatus("Starting the virtual machine…")
        vm.start { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                log("VM started")
                self.statusLabel.isHidden = true
                self.vmView.isHidden = false
                if self.isOnScreen { self.awaitDesktop() }
                self.window.makeFirstResponder(self.vmView)
                self.matchDisplayToViewInPoints()
                self.guestChannel.attach(to: vm)
                // Ubuntu has stopped its services and its file systems; all that is left
                // is the kernel's power-off. Now and then the virtual machine does not
                // notice it. Then it is stopped here, which loses nothing.
                self.guestChannel.onHalting = { [weak self] in
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.stopAfterHalting) {
                        guard let self, self.isRunning else { return }
                        log("The guest powered off but the virtual machine kept running, stopping it")
                        self.forceStop()
                    }
                }
                self.onStart?(vm)
            case .failure(let error):
                log("VM failed to start: \(error.localizedDescription)")
                self.setStatus("The virtual machine failed to start.\n\(error.localizedDescription)")
                self.reportStopped()
            }
        }
    }

    // MARK: Non-Retina display size

    @objc private func viewFrameChanged(_ notification: Notification) {
        // A live resize sends a stream of frame changes. Reconfigure once it settles.
        resizeDebounce?.invalidate()
        resizeDebounce = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) {
            [weak self] _ in self?.matchDisplayToViewInPoints()
        }
    }

    private func matchDisplayToViewInPoints() {
        guard !retina, let display = vm?.graphicsDevices.first?.displays.first else { return }
        let size = vmView.bounds.size
        guard size.width >= 320, size.height >= 200, display.sizeInPixels != size else { return }
        do {
            try display.reconfigure(sizeInPixels: size)
        } catch {
            log("Display reconfigure failed: \(error.localizedDescription)")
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
            vm.resume { [self] _ in askGuestToShutDown(vm) }
        } else {
            askGuestToShutDown(vm)
        }
        // In the common run loop modes, so that it also fires while the app is quitting.
        let timer = Timer(timeInterval: Self.shutdownTimeout, repeats: false) { [weak self] _ in
            log("Guest did not shut down in \(Int(Self.shutdownTimeout)) s, stopping by force")
            self?.forceStop()
        }
        RunLoop.main.add(timer, forMode: .common)
        forceStopTimer = timer
        // A program in Ubuntu can hold a shutdown back (unsaved work, a package being
        // installed). Overriding it is still a normal shutdown, and better than a power cut.
        let insist = Timer(timeInterval: Self.insistAfter, repeats: false) { [weak self] _ in
            guard let self, isRunning else { return }
            if guestChannel.requestPowerOff(now: true) {
                log("Guest still running after \(Int(Self.insistAfter)) s, asked again without waiting for its programs")
            }
        }
        RunLoop.main.add(insist, forMode: .common)
        insistTimer = insist
    }

    /// Two requests, because neither is enough alone. The agent starts a normal shutdown at
    /// once, but an older agent does not know the command. The power button reaches every
    /// guest, but with a user logged in GNOME answers it with a dialog that waits 60 s.
    private func askGuestToShutDown(_ vm: VZVirtualMachine) {
        let agentAsked = guestChannel.requestPowerOff()
        do {
            try vm.requestStop()
            log("Asked the guest to shut down" + (agentAsked ? "" : " (power button only, no agent)"))
        } catch {
            log("requestStop failed: \(error.localizedDescription)")
            if !agentAsked { forceStop() }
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
            vm.resume { [self] result in
                switch result {
                case .success: guestChannel.sendTime()
                case .failure(let error): log("Resume failed: \(error.localizedDescription)")
                }
            }
        }
    }

    var isPaused: Bool { vm?.state == .paused }
    var canTogglePause: Bool { vm.map { $0.canPause || $0.canResume } ?? false }

    private func reportStopped() {
        forceStopTimer?.invalidate()
        forceStopTimer = nil
        insistTimer?.invalidate()
        insistTimer = nil
        guard !stoppedReported else { return }
        stoppedReported = true
        onStopped?()
    }

    // MARK: NSWindowDelegate

    /// Asked when the window's close button is used on a running machine. True: the
    /// window was only put away and the machine goes on (it is in use for its programs).
    var onCloseRequest: (() -> Bool)?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isRunning else { return true }
        if onCloseRequest?() == true { return false }
        requestShutdown()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        reportStopped()
    }

    // MARK: Dropped files

    private func droppedFiles(_ sender: NSDraggingInfo) -> [URL] {
        let objects = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isRunning && onDrop != nil && !droppedFiles(sender).isEmpty ? .copy : []
    }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = droppedFiles(sender)
        guard isRunning, let onDrop, !files.isEmpty else { return false }
        onDrop(files)
        return true
    }

    /// Tells the user about something that went wrong, on the window.
    func showProblem(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.beginSheetModal(for: window)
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

/// A view that draws but never takes mouse events, so they reach the view underneath.
private final class PassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
