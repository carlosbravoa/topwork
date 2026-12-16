import AVFoundation
import AppKit
import Virtualization

/// The app delegate of a process that runs one virtual machine.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let instanceName: String
    private var portForwarder: PortForwarder?
    private var fileSender: FileSender?
    private var linuxApps: LinuxApps?
    private var vmWindow: VMWindow!
    private let usbMenuDelegate = USBMenuDelegate()
    private var signalSources: [DispatchSourceSignal] = []
    private var readyToQuit = false
    /// True once macOS was told that the quit goes on when the guest has stopped.
    private var quitPending = false
    private var ownsPIDFile = false
    private var programsOnly = CommandLine.arguments.contains("--programs")
    private let startedForPrograms = CommandLine.arguments.contains("--programs")
    /// Keeps App Nap away: a VM has to keep its timing when the window is hidden or the
    /// screen is locked.
    private let activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
        reason: "Running a virtual machine")
    /// Keeps the prototype GPU and its window alive.
    private var customGPUObjects: [Any] = []

    init(instanceName: String) {
        self.instanceName = instanceName
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
        vmWindow = VMWindow(title: "\(instanceName) — Ubuntu")
        if !programsOnly { NSApp.applicationIconImage = Self.desktopDockIcon }
        usbMenuDelegate.window = vmWindow
        vmWindow.onStopped = { [weak self] in
            guard let self else { return }
            readyToQuit = true
            if quitPending {
                NSApp.reply(toApplicationShouldTerminate: true)
            } else {
                NSApp.terminate(nil)
            }
        }
        // `--programs`: started to show Linux programs, not the desktop. The desktop's
        // window stays away until it is asked for (the manager's Show Window, the Dock).
        if programsOnly {
            // No Dock icon of its own: each program's launcher app is in the Dock for it.
            NSApp.setActivationPolicy(.accessory)
        } else {
            vmWindow.show()
            NSApp.activate(ignoringOtherApps: true)
        }
        // The close button of the desktop's window, on a machine that also shows programs
        // (or was started for them), puts the desktop away instead of shutting down.
        vmWindow.onCloseRequest = { [weak self] in
            guard let self, self.startedForPrograms || self.linuxApps?.hasPrograms == true else { return false }
            self.hideDesktop()
            return true
        }
        handleTerminationSignals()

        guard VZVirtualMachine.isSupported else {
            vmWindow.setStatus("Virtualization is not supported on this Mac.")
            return
        }
        Task { @MainActor in
            do {
                if let pid = InstanceStore.runningPID(instanceName), pid != getpid() {
                    // Already running: bring that window forward instead of a second copy.
                    log("“\(instanceName)” is already running (process \(pid)); showing it")
                    NSRunningApplication(processIdentifier: pid)?.activate()
                    exit(0)
                }
                let instance = try Instance.load(name: instanceName)
                log("Instance directory: \(instance.directory.path)")
                // The manager finds running virtual machines through this file.
                try? "\(getpid())\n".write(
                    to: InstanceStore.pidURL(instanceName), atomically: true, encoding: .utf8)
                ownsPIDFile = true
                try? FileManager.default.removeItem(at: instance.readyURL)
                let window = vmWindow!
                try await ImagePreparer(instance: instance) { text in
                    log(text)
                    DispatchQueue.main.async { window.setStatus(text) }
                }.prepare()
                var customDevices: [NSObject] = []
                if instance.settings.usesCustomGPU {
                    if #available(macOS 27.0, *) {
                        let gpu = CustomGPU(
                            width: VMConfig.initialDisplaySize.width,
                            height: VMConfig.initialDisplaySize.height,
                            accelerated: instance.settings.customGPUIsAccelerated,
                            vulkan: instance.settings.offersVulkan)
                        customDevices.append(gpu.makeConfiguration())
                        let faultURL = instance.faultURL
                        gpu.onStall = { [weak self] in
                            // Off the main queue, which may be waiting for the renderer too.
                            let text = "Graphics of “\(instance.name)” stopped responding. "
                            try? (text + "Ubuntu was shut down.").write(
                                to: faultURL, atomically: true, encoding: .utf8)
                            var answered = false
                            DispatchQueue.main.async {
                                answered = true
                                log("Shutting the guest down after the graphics fault")
                                self?.vmWindow.requestShutdown()
                                self?.openManager(nil)
                            }
                            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                                guard !answered else { return }
                                // Nothing in this process can stop the machine in an
                                // orderly way any more. Ending it is what is left.
                                try? (text + "The virtual machine was ended; Ubuntu was not shut down, "
                                    + "and its file system is checked at the next start.").write(
                                    to: faultURL, atomically: true, encoding: .utf8)
                                log("The main queue does not answer either, ending the process")
                                exit(70)
                            }
                        }
                        // `kill -USR1 <pid>` saves the current frame in the instance directory.
                        let frameURL = instance.directory.appendingPathComponent("frame.png")
                        signal(SIGUSR1, SIG_IGN)
                        let dump = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
                        let viewURL = instance.directory.appendingPathComponent("frame-view.png")
                        dump.setEventHandler { [weak self] in
                            log(gpu.saveLastFrame(to: frameURL)
                                ? "Custom GPU: frame saved to \(frameURL.path)"
                                : "Custom GPU: no frame to save")
                            // The same as the window shows it, with the pointer.
                            _ = self?.vmWindow.saveCustomViewPicture(to: viewURL)
                        }
                        dump.resume()
                        signalSources.append(dump)
                        // `kill -USR2 <pid>` steps the window through a few sizes. A test
                        // aid for display resizing when nobody can drag the window.
                        signal(SIGUSR2, SIG_IGN)
                        let resize = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
                        var step = 0
                        resize.setEventHandler { [weak self] in
                            let sizes = [NSSize(width: 1000, height: 700), NSSize(width: 1440, height: 900),
                                NSSize(width: 1280, height: 800)]
                            self?.vmWindow.window.setContentSize(sizes[step % sizes.count])
                            step += 1
                        }
                        resize.resume()
                        signalSources.append(resize)
                        if instance.settings.customGPUIsMainDisplay {
                            vmWindow.showFrames(from: gpu)
                            customGPUObjects = [gpu]
                        } else {
                            let gpuWindow = CustomGPUWindow(
                                title: "Custom virtio-gpu — \(instanceName)", gpu: gpu)
                            gpuWindow.show()
                            customGPUObjects = [gpu, gpuWindow]
                        }
                    } else {
                        log("GPU acceleration needs macOS 27; using the standard display")
                    }
                }
                vmWindow.onStart = { vm in
                    let forwarder = PortForwarder(instance: instance, vm: vm)
                    forwarder.start()
                    self.portForwarder = forwarder
                    var reader: LinuxAppSession.ResourceReader?
                    if #available(macOS 27.0, *),
                        let gpu = self.customGPUObjects.first as? CustomGPU, gpu.accelerated
                    {
                        reader = LinuxAppSession.ResourceReader(
                            read: { gpu.readResource($0, alpha: $1, completion: $2) },
                            copy: { gpu.copyResource($0, crop: $1, into: $2, completion: $3) })
                    }
                    let apps = LinuxApps(instance: instance, vm: vm, readResource: reader)
                    // Ready for the manager: with programs in Mac windows when their list
                    // was answered, otherwise when the guest agent answers.
                    if !instance.settings.customGPUIsAccelerated {
                        self.vmWindow.guestChannel.onPong = {
                            try? "".write(to: instance.readyURL, atomically: true, encoding: .utf8)
                        }
                    }
                    apps.onShowDesktop = { [weak self] in self?.showDesktop() }
                    apps.onDesktopPicture = { [weak self] url in
                        guard let self, self.vmWindow.isOnScreen else { return false }
                        return self.vmWindow.saveCustomViewPicture(to: url)
                    }
                    apps.onHideDesktop = { [weak self] in self?.hideDesktop() }
                    apps.onPointerTest = { [weak self] x, y in self?.vmWindow.testPointer(x, y) }
                    apps.onClickTest = { [weak self] x, y in self?.vmWindow.testClick(x, y) }
                    apps.onDesktopSize = { [weak self] w, h in
                        self?.vmWindow.window.setContentSize(NSSize(width: w, height: h))
                    }
                    apps.onUSB = { [weak self] words in
                        if #available(macOS 27.0, *) {
                            (self?.vmWindow.usb as? USBPassthrough)?.script(words)
                        }
                    }
                    self.noteDesktop()
                    apps.watchRequests()
                    // Keeps the manager's list of this machine's programs current.
                    // Patience: the first start of a new virtual machine takes minutes on 24.04.
                    apps.refreshPrograms(patience: 900)
                    apps.updateProgramSupport(patience: 900)
                    apps.showsNotifications = { [weak self] in self?.vmWindow.isOnScreen != true }
                    apps.listenForEvents()
                    self.watchIdle(apps)
                    self.linuxApps = apps
                    let sender = FileSender(instance: instance, vm: vm)
                    sender.watchRequests()
                    self.fileSender = sender
                    self.vmWindow.onDrop = { [weak self] files in
                        sender.send(files) { result in
                            switch result {
                            case .success(let done):
                                log("Dropped: \(done.count) item(s) sent to \(done.folder) in Ubuntu")
                            case .failure(let error):
                                log("Dropped files not sent: \(error.localizedDescription)")
                                self?.vmWindow.showProblem(
                                    "The files were not copied to Ubuntu", error.localizedDescription)
                            }
                        }
                    }
                }
                // Ask for the microphone now, at a moment the user expects, and not whenever
                // Ubuntu first opens the device. Without the permission the guest gets none.
                var configured = instance
                if configured.settings.microphone {
                    let allowed: Bool
                    switch AVCaptureDevice.authorizationStatus(for: .audio) {
                    case .authorized: allowed = true
                    case .notDetermined: allowed = await AVCaptureDevice.requestAccess(for: .audio)
                    default: allowed = false
                    }
                    if !allowed {
                        log("No permission for the microphone: the guest gets no microphone")
                        configured.settings.microphone = false
                    }
                }
                // The Mac user folders: macOS asks for permission at the first access to
                // Desktop, Documents and Downloads. Reading them now places the requests at
                // the start instead of the first access by Ubuntu.
                if configured.settings.sharing == InstanceSettings.sharingUserFolders {
                    let folders = Instance.userFolderURLs
                    DispatchQueue.global(qos: .userInitiated).async {
                        for folder in folders {
                            do {
                                _ = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                            } catch {
                                log("Sharing: no access to \(folder.path): \(error.localizedDescription)")
                            }
                        }
                    }
                }
                vmWindow.start(
                    with: try VMConfig.build(for: configured, customDevices: customDevices),
                    retina: instance.settings.retina)
            } catch {
                log("Error: \(error.localizedDescription)")
                vmWindow.setStatus(error.localizedDescription)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if readyToQuit || !vmWindow.isRunning { return .terminateNow }
        // Not a refusal: that would also cancel a logout or shutdown of the Mac. The quit
        // goes on when the guest has stopped.
        quitPending = true
        vmWindow.requestShutdown()
        return .terminateLater
    }

    private var idleSince: Date?
    private var idleTimer: Timer?

    /// A machine started for its programs shuts down some minutes after the last one
    /// closed, if its settings say so. Not while the desktop's window is on screen.
    private func watchIdle(_ apps: LinuxApps) {
        idleTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            guard let self else { return }
            // The setting is read again each time: the manager may have changed it.
            let minutes = (try? Instance.load(name: self.instanceName))?.settings.programsIdleMinutes ?? 0
            guard minutes > 0, self.programsOnly, !self.vmWindow.isOnScreen, !apps.hasPrograms,
                self.vmWindow.isRunning
            else {
                self.idleSince = nil
                return
            }
            let since = self.idleSince ?? Date()
            self.idleSince = since
            if Date().timeIntervalSince(since) >= Double(minutes) * 60 {
                log("No Linux program for \(minutes) minutes: shutting down")
                self.idleSince = nil
                self.vmWindow.requestShutdown()
            }
        }
    }

    /// The two ways to use a running machine, switched while it runs: its desktop in a
    /// window, or only its programs in Mac windows. The desktop session in the guest runs
    /// either way; this shows or puts away its window, and with it this process's place
    /// in the Dock.
    private func showDesktop() {
        let wasProgramsOnly = programsOnly
        programsOnly = false
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = Self.desktopDockIcon
        vmWindow.show()
        vmWindow.awaitDesktop()
        if #available(macOS 27.0, *), wasProgramsOnly { (vmWindow.usb as? USBPassthrough)?.restart() }
        NSApp.activate(ignoringOtherApps: true)
        noteDesktop()
    }

    /// The icon of Topwork with a display mark, so that a virtual machine's desktop and the
    /// manager differ in the Dock.
    private static let desktopDockIcon: NSImage = {
        let base = NSApp.applicationIconImage ?? NSImage()
        let size = NSSize(width: 512, height: 512)
        return NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            let badge = NSRect(x: 286, y: 30, width: 196, height: 196)
            NSColor.white.setFill()
            NSBezierPath(ovalIn: badge).fill()
            NSColor(white: 0, alpha: 0.2).setStroke()
            let ring = NSBezierPath(ovalIn: badge.insetBy(dx: 2, dy: 2))
            ring.lineWidth = 4
            ring.stroke()
            let configuration = NSImage.SymbolConfiguration(pointSize: 100, weight: .semibold)
                .applying(.init(paletteColors: [.darkGray]))
            if let symbol = NSImage(systemSymbolName: "display", accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
            {
                let fitted = min(128 / symbol.size.width, 112 / symbol.size.height)
                let drawn = NSSize(width: symbol.size.width * fitted, height: symbol.size.height * fitted)
                symbol.draw(in: NSRect(
                    x: badge.midX - drawn.width / 2, y: badge.midY - drawn.height / 2,
                    width: drawn.width, height: drawn.height))
            }
            return true
        }
    }()

    private func hideDesktop() {
        guard vmWindow.isRunning else { return }
        log("Desktop put away; the machine runs on for its programs")
        programsOnly = true
        vmWindow.hide()
        NSApp.setActivationPolicy(.accessory)
        noteDesktop()
    }

    /// Tells the manager whether the desktop's window is shown, through a file.
    private func noteDesktop() {
        guard let instance = try? Instance.load(name: instanceName) else { return }
        if vmWindow.isOnScreen {
            try? "".write(to: instance.desktopShownURL, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: instance.desktopShownURL)
        }
        vmWindow.guestChannel.desktopWanted = vmWindow.isOnScreen
    }

    @objc private func hideDesktopFromMenu(_ sender: Any?) { hideDesktop() }

    /// Without the desktop's window the machine keeps running for its programs' windows,
    /// also between two of them; it is stopped from the manager or by quitting.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !programsOnly }

    /// A click on the Dock icon, or the manager's Show Window, with no window on screen:
    /// the desktop's window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // The Dock icon of this process stands for the desktop: a click brings the desktop's
        // window forward, also when windows of Linux programs are open.
        if !hasVisibleWindows { log("Reopened with no window on screen: showing the desktop") }
        showDesktop()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        linuxApps?.endLaunchers()
        if let instance = try? Instance.load(name: instanceName) {
            // The launchers of the apps that were open. With Open With they stay.
            if !instance.settings.appsInOpenWith {
                try? FileManager.default.removeItem(at: ProgramStore.runningLauncherDirectory(instance))
            }
            try? FileManager.default.removeItem(at: instance.desktopShownURL)
            try? FileManager.default.removeItem(at: instance.readyURL)
        }
        portForwarder?.stop()
        if ownsPIDFile { try? FileManager.default.removeItem(at: InstanceStore.pidURL(instanceName)) }
    }

    /// Ctrl-C in the terminal that ran `make run` shuts the guest down instead of killing it.
    private func handleTerminationSignals() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            // Through the run loop, not from this block: `terminate` waits inside itself for
            // the guest to stop, and the main queue would stand still for that long.
            source.setEventHandler {
                RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
            }
            source.resume()
            signalSources.append(source)
        }
        // For tests without a screen: `kill -TSTP` pauses the VM or resumes it, like the menu.
        signal(SIGTSTP, SIG_IGN)
        let pause = DispatchSource.makeSignalSource(signal: SIGTSTP, queue: .main)
        pause.setEventHandler { [weak self] in self?.vmWindow.togglePause() }
        pause.resume()
        signalSources.append(pause)
    }

    // MARK: Menu

    private func makeMenu() -> NSMenu {
        let main = NSMenu()

        let app = NSMenu()
        app.addItem(withTitle: "About Topwork", action: #selector(AboutPanel.show(_:)), keyEquivalent: "")
            .target = AboutPanel.shared
        app.addItem(.separator())
        app.addItem(withTitle: "Hide", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenu: app, title: "Topwork")

        let machine = NSMenu(title: "Virtual Machine")
        machine.addItem(withTitle: "Switch to Apps-only Mode", action: #selector(hideDesktopFromMenu(_:)), keyEquivalent: "")
        machine.addItem(withTitle: "Pause", action: #selector(togglePause(_:)), keyEquivalent: "")
        machine.addItem(.separator())
        machine.addItem(withTitle: "Shut Down Guest", action: #selector(shutDown(_:)), keyEquivalent: "")
        machine.addItem(withTitle: "Force Stop", action: #selector(forceStop(_:)), keyEquivalent: "")
        machine.addItem(.separator())
        machine.addItem(withTitle: "Ping Guest Agent", action: #selector(pingGuest(_:)), keyEquivalent: "")
        machine.addItem(.separator())
        machine.addItem(
            withTitle: "All Virtual Machines…", action: #selector(openManager(_:)), keyEquivalent: "")
        main.addItem(submenu: machine, title: "Virtual Machine")

        if #available(macOS 27.0, *), USBPassthrough.isEntitled,
            (try? Instance.load(name: instanceName))?.settings.usbPassthrough == true
        {
            // Filled when opened: the USB devices of the Mac, ticked when attached to Ubuntu.
            let usb = NSMenu(title: "USB")
            usb.delegate = usbMenuDelegate
            main.addItem(submenu: usb, title: "USB")
        }

        let view = NSMenu(title: "View")
        let fullScreen = view.addItem(
            withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        main.addItem(submenu: view, title: "View")

        return main
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(togglePause(_:)):
            item.title = vmWindow.isPaused ? "Resume" : "Pause"
            return vmWindow.canTogglePause
        case #selector(shutDown(_:)), #selector(forceStop(_:)):
            return vmWindow.isRunning
        case #selector(pingGuest(_:)):
            return vmWindow.guestChannel.isConnected
        default:
            return true
        }
    }

    @objc private func togglePause(_ sender: Any?) { vmWindow.togglePause() }
    @objc private func shutDown(_ sender: Any?) { vmWindow.requestShutdown() }
    @objc private func forceStop(_ sender: Any?) { vmWindow.forceStop() }
    @objc private func pingGuest(_ sender: Any?) { vmWindow.guestChannel.ping() }

    /// Opens the manager, which is the app this helper lives in (or this app itself when it
    /// was started with an instance name).
    @objc private func openManager(_ sender: Any?) {
        var url = Bundle.main.bundleURL
        if url.deletingLastPathComponent().lastPathComponent == "Helpers" {
            url = url.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = url == Bundle.main.bundleURL
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in }
    }
}

extension NSMenu {
    fileprivate func addItem(submenu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        addItem(item)
    }
}

// Developer check: `--convert-qcow2 <image> <raw>` runs the image converter and exits.
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--convert-qcow2" {
    do {
        try QCOW2.convert(
            URL(fileURLWithPath: CommandLine.arguments[2]),
            toRaw: URL(fileURLWithPath: CommandLine.arguments[3]))
        exit(0)
    } catch {
        log("Error: \(error.localizedDescription)")
        exit(1)
    }
}

/// The app delegate of the manager: the window that lists the virtual machines.
@MainActor
final class ManagerAppDelegate: NSObject, NSApplicationDelegate {
    private var controller: ManagerWindowController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
        controller = ManagerWindowController()
        controller.show()
        NSApp.activate(ignoringOtherApps: true)
        // Launchers made by an earlier version, or from another place of this app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            ProgramStore.refreshLaunchers()
            ProgramStore.syncAllLaunchers()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        controller.show()
        return true
    }

    private func makeMenu() -> NSMenu {
        let main = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "About Topwork", action: #selector(AboutPanel.show(_:)), keyEquivalent: "")
            .target = AboutPanel.shared
        app.addItem(.separator())
        app.addItem(withTitle: "Hide", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenu: app, title: "Topwork")

        let file = NSMenu(title: "File")
        file.addItem(
            withTitle: "New Virtual Machine…", action: #selector(newVM(_:)), keyEquivalent: "n")
        file.addItem(
            withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(submenu: file, title: "File")

        // Text fields in the manager need the standard editing commands.
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(
            withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(submenu: edit, title: "Edit")

        let window = NSMenu(title: "Window")
        window.addItem(
            withTitle: "Virtual Machines", action: #selector(showManager(_:)), keyEquivalent: "0")
        main.addItem(submenu: window, title: "Window")
        return main
    }

    /// The menu of Topwork's icon in the Dock (right click, or click and hold): the Linux
    /// programs of the running virtual machines, to open one without the manager's window. With
    /// one machine they are listed directly; with several, under each machine's name.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let model = controller.model
        model.reload()
        let machines = model.items.compactMap { item -> (VMItem, [LinuxProgram])? in
            // Of the running virtual machines; the manager's window lists the programs of
            // the stopped ones.
            guard item.isRunning, item.instance.settings.customGPUIsAccelerated else { return nil }
            let programs = ProgramStore.load(item.instance)
            return programs.isEmpty ? nil : (item, programs)
        }
        let running = model.items.filter(\.isRunning)
        guard !machines.isEmpty || !running.isEmpty else { return nil }
        func entries(_ item: VMItem, _ programs: [LinuxProgram]) -> NSMenu {
            let menu = NSMenu(title: item.id)
            for program in programs {
                let entry = NSMenuItem(title: program.name, action: #selector(openProgram(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = [item.id, program.name]
                if let url = program.iconURL, let image = NSImage(contentsOf: url) {
                    image.size = NSSize(width: 16, height: 16)
                    entry.image = image
                }
                menu.addItem(entry)
            }
            return menu
        }
        let menu = NSMenu()
        if !machines.isEmpty {
            let applications: NSMenu
            if machines.count == 1 {
                applications = entries(machines[0].0, machines[0].1)
            } else {
                applications = NSMenu(title: "Applications")
                for (item, programs) in machines {
                    applications.addItem(submenu: entries(item, programs), title: item.id)
                }
            }
            menu.addItem(submenu: applications, title: "Applications")
        }
        // Each running machine: its desktop's window, shown or put away.
        for item in running {
            let shown = item.desktopShown
            let entry = NSMenuItem(
                title: (shown ? "Switch to Apps-only Mode" : "Switch to Full-desktop Mode") + (running.count > 1 ? ": \(item.id)" : ""),
                action: #selector(toggleDesktop(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = item.id
            menu.addItem(entry)
        }
        return menu
    }

    @objc private func toggleDesktop(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        controller.model.toggleDesktop(name)
    }

    @objc private func openProgram(_ sender: NSMenuItem) {
        guard let names = sender.representedObject as? [String], names.count == 2,
            let item = controller.model.items.first(where: { $0.id == names[0] }),
            let program = ProgramStore.load(item.instance).first(where: { $0.name == names[1] })
        else { return }
        do {
            try ProgramStore.open(program, on: item.instance)
        } catch {
            controller.model.errorMessage = error.localizedDescription
            controller.show()
        }
    }

    @objc private func newVM(_ sender: Any?) {
        controller.show()
        controller.model.showingNewSheet = true
    }

    @objc private func showManager(_ sender: Any?) { controller.show() }
}

// Verbs for scripts and agents (`--list`, `--start`, `--stop`, `--exec`, `--windows`,
// `--screenshot`) and the MCP server (`--mcp`): see Agent.swift.
if let status = AgentTools.runCommandLine(CommandLine.arguments) { exit(status) }

// Developer check: `--snapshot <manager|new|instance name> <png>` renders the manager's views.
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--snapshot" {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let ok = MainActor.assumeIsolated {
        ManagerWindowController.snapshot(
            CommandLine.arguments[2], to: URL(fileURLWithPath: CommandLine.arguments[3]))
    }
    exit(ok ? 0 : 1)
}

// `--forward <name> <ubuntu port> [mac port]` adds a forwarded port, as the manager's
// Port Forwarding section does. A running virtual machine picks it up at once.
if (4...5).contains(CommandLine.arguments.count), CommandLine.arguments[1] == "--forward" {
    let ok = MainActor.assumeIsolated { () -> Bool in
        let model = ManagerModel(polling: false)
        let name = CommandLine.arguments[2]
        model.forwardGuestPort = CommandLine.arguments[3]
        model.forwardHostPort = CommandLine.arguments.count == 5 ? CommandLine.arguments[4] : ""
        guard let item = model.items.first(where: { $0.id == name }),
            model.forwardDraft(for: item.instance.settings) != nil
        else {
            log("Error: no such virtual machine, a port that is not a number from 1 to 65535, or a Mac port that is already forwarded")
            return false
        }
        model.addForward(to: name)
        if let message = model.errorMessage { log("Error: \(message)") }
        return model.errorMessage == nil
    }
    exit(ok ? 0 : 1)
}

// `--send <name> <file or folder>…` copies files of the Mac into the Downloads folder of a
// running virtual machine, as dropping them on its window does.
// --programs-setup <vm>: gives a running virtual machine its program support.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--programs-setup" {
    guard let instance = try? Instance.load(name: CommandLine.arguments[2]) else {
        FileHandle.standardError.write(Data("No virtual machine named \(CommandLine.arguments[2]).\n".utf8))
        exit(1)
    }
    if let problem = ProgramSetup.run(instance) {
        FileHandle.standardError.write(Data((problem + "\n").utf8))
        exit(1)
    }
    print("App support is set up in \(instance.name).")
    exit(0)
}

if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--send" {
    do {
        let instance = try Instance.load(name: CommandLine.arguments[2])
        guard InstanceStore.runningPID(instance.name) != nil else {
            throw TopworkError("“\(instance.name)” is not running.")
        }
        let paths = CommandLine.arguments.dropFirst(3).map {
            URL(fileURLWithPath: $0).standardizedFileURL.path
        }
        try paths.joined(separator: "\n").write(
            to: FileSender.requestURL(instance), atomically: true, encoding: .utf8)
        exit(0)
    } catch {
        log("Error: \(error.localizedDescription)")
        exit(1)
    }
}

// `--apps <name> run|rungpu <scale> <command>` shows a Linux program of a running virtual
// machine in Mac windows. `dump`, `click`, `key`, `resize` and `close` are for tests.
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--apps" {
    do {
        let instance = try Instance.load(name: CommandLine.arguments[2])
        if ["applications", "openwith"].contains(CommandLine.arguments[3]) {
            // What the two switches under Apps in the manager do: `applications on|off`.
            guard CommandLine.arguments.count == 5, ["on", "off"].contains(CommandLine.arguments[4]) else {
                throw TopworkError("Usage: --apps <name> \(CommandLine.arguments[3]) on|off")
            }
            let on = CommandLine.arguments[4] == "on"
            let applications = CommandLine.arguments[3] == "applications"
            var changed = instance
            if applications { changed.settings.appsInApplications = on } else { changed.settings.appsInOpenWith = on }
            try changed.save()
            ProgramStore.syncLaunchersNow(instance.name, leavingApplications: applications && !on)
            exit(0)
        }
        if CommandLine.arguments[3] == "start", CommandLine.arguments.count >= 5 {
            // What a click on a program in the manager does: `start <program's name>`.
            let name = CommandLine.arguments.dropFirst(4).joined(separator: " ")
            guard let program = ProgramStore.load(instance).first(where: { $0.name == name }) else {
                log("No program named “\(name)” in the list of \(instance.name)")
                exit(1)
            }
            try ProgramStore.open(program, on: instance)
            RunLoop.main.run(until: Date().addingTimeInterval(2))
            exit(0)
        }
        let list = LinuxApps.listURL(instance)
        try? FileManager.default.removeItem(at: list)
        // `openfiles <command> <file>…` keeps its words apart with tabs: paths have spaces.
        // `launch <launcher's process> <command> <file>…` is what a launcher app sends.
        let verb = CommandLine.arguments[3]
        let opensFiles = verb == "openfiles" || verb == "launch"
        let request = CommandLine.arguments.dropFirst(3).joined(separator: opensFiles ? "\t" : " ")
        if opensFiles || verb == "open" {
            try LinuxApps.post(request, to: instance)
        } else {
            try request.write(to: LinuxApps.requestURL(instance), atomically: true, encoding: .utf8)
        }
        if opensFiles || verb == "open", InstanceStore.runningPID(instance.name) == nil {
            // The machine is stopped: start it for its programs. It takes the request when it is up.
            try InstanceStore.growDiskIfNeeded(instance)
            try VMLauncher.start(instance.name, programsOnly: true)
            RunLoop.main.run(until: Date().addingTimeInterval(3))
        }
        if CommandLine.arguments[3] == "list" {
            // The answer comes back through a file, written by the VM's process.
            for _ in 0..<50 {
                if let text = try? String(contentsOf: list, encoding: .utf8) {
                    print(text, terminator: "")
                    try? FileManager.default.removeItem(at: list)
                    exit(0)
                }
                usleep(100_000)
            }
            log("No answer. Is the virtual machine running, with programs-runner.py started in it?")
            exit(1)
        }
        exit(0)
    } catch {
        log("Error: \(error.localizedDescription)")
        exit(1)
    }
}

// Developer check: `--create <name> [--release=<codename>] [--new-base] [--vulkan] [--password-stdin] [shared folder]` does what the manager's New sheet does
// with its default values, starts the virtual machine through the helper app, and exits.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--create" {
    let ok = MainActor.assumeIsolated { () -> Bool in
        let model = ManagerModel(polling: false)
        model.resetDraft()
        var password: String?
        var appsOnly = false
        // `--release=<codename>` picks the Ubuntu release; other arguments are shared folders.
        for argument in CommandLine.arguments.dropFirst(3) {
            if argument.hasPrefix("--release=") {
                model.draft.release = String(argument.dropFirst("--release=".count))
            } else if argument == "--new-base" {
                // Builds the base image of the release again, as the New sheet offers.
                model.draftRebuildBase = true
            } else if argument == "--vulkan" {
                model.draft.vulkan = true
            } else if argument == "--apps-only" {
                // The first start in Apps-only mode, without the desktop window.
                appsOnly = true
            } else if argument.hasPrefix("--sharing=") {
                // `none`, `folders` or `userFolders`, as the Share menu of the New sheet.
                model.draft.sharing = String(argument.dropFirst("--sharing=".count))
            } else if argument.hasPrefix("--read-only=") {
                // A shared folder that Ubuntu can read and cannot change.
                let folder = String(argument.dropFirst("--read-only=".count))
                model.draft.sharedFolders.append(folder)
                model.draft.readOnlyFolders.append(folder)
            } else if argument == "--password-stdin" {
                // The password for the user `ubuntu`, as one line on standard input.
                password = readLine(strippingNewline: true)
            } else {
                model.draft.sharedFolders.append(argument)
            }
        }
        if let chosen = password, chosen.isEmpty {
            log("Error: --password-stdin read an empty password")
            return false
        }
        if model.draftRebuildBase { ImagePreparer.discardBaseImage(release: model.draft.release) }
        let created = model.create(
            name: CommandLine.arguments[2], settings: model.draft, start: !appsOnly, password: password)
        if created, appsOnly { model.start(CommandLine.arguments[2], programsOnly: true) }
        if let message = model.errorMessage { log("Error: \(message)") }
        return created
    }
    // Give the launch request time to leave this process.
    RunLoop.main.run(until: Date().addingTimeInterval(3))
    exit(ok ? 0 : 1)
}

// With an instance name this process runs that virtual machine; without, it is the manager.
let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
let application = NSApplication.shared
let delegate: NSApplicationDelegate
if let name = arguments.first {
    // Started from the Finder or the manager, there is no terminal: keep a log per instance.
    if isatty(STDERR_FILENO) == 0 {
        let logURL = Instance.supportDirectory.appendingPathComponent("\(name)/vm.log")
        try? FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        freopen(logURL.path, "a", stderr)
        setvbuf(stderr, nil, _IOLBF, 0)
    }
    delegate = AppDelegate(instanceName: name)
} else {
    delegate = MainActor.assumeIsolated { ManagerAppDelegate() }
}
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()

/// The standard About panel: icon, name, version and build, and where the project lives.
final class AboutPanel: NSObject {
    static let shared = AboutPanel()

    /// "0.4.0 (1a2b3c4)": the version, and the commit the app was built from.
    static var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    @objc func show(_ sender: Any?) {
        let credits = NSMutableAttributedString(
            string: "Ubuntu desktop virtual machines for the Mac.\nFree software under the GPL-3.0.\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        let address = "https://github.com/carlosbravoa/topwork"
        credits.append(NSAttributedString(
            string: address,
            attributes: [.font: NSFont.systemFont(ofSize: 11), .link: URL(string: address)!]))
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        credits.addAttribute(.paragraphStyle, value: centred, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// The USB menu is built before the virtual machine exists; it is passed on once it does.
final class USBMenuDelegate: NSObject, NSMenuDelegate {
    var window: VMWindow?

    func menuNeedsUpdate(_ menu: NSMenu) {
        if #available(macOS 27.0, *), let usb = window?.usb as? USBPassthrough {
            usb.menuNeedsUpdate(menu)
        } else {
            menu.removeAllItems()
            menu.addItem(withTitle: "The virtual machine is not running", action: nil, keyEquivalent: "")
        }
    }
}
