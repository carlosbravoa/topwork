import AppKit
import Virtualization

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let instanceName: String
    private var vmWindow: VMWindow!
    private var signalSources: [DispatchSourceSignal] = []
    private var readyToQuit = false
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
        vmWindow = VMWindow(title: "Multipass Desktop PoC — \(instanceName)")
        vmWindow.onStopped = { [weak self] in
            self?.readyToQuit = true
            NSApp.terminate(nil)
        }
        vmWindow.show()
        NSApp.activate(ignoringOtherApps: true)
        handleTerminationSignals()

        guard VZVirtualMachine.isSupported else {
            vmWindow.setStatus("Virtualization is not supported on this Mac.")
            return
        }
        Task { @MainActor in
            do {
                let instance = try Instance.load(name: instanceName)
                log("Instance directory: \(instance.directory.path)")
                let window = vmWindow!
                try await ImagePreparer(instance: instance) { text in
                    log(text)
                    DispatchQueue.main.async { window.setStatus(text) }
                }.prepare()
                var customDevices: [NSObject] = []
                if instance.settings.customGPU {
                    if #available(macOS 27.0, *) {
                        let gpu = CustomGPU(
                            width: VMConfig.initialDisplaySize.width,
                            height: VMConfig.initialDisplaySize.height,
                            accelerated: instance.settings.customGPU3D)
                        customDevices.append(gpu.makeConfiguration())
                        // `kill -USR1 <pid>` saves the current frame in the instance directory.
                        let frameURL = instance.directory.appendingPathComponent("frame.png")
                        signal(SIGUSR1, SIG_IGN)
                        let dump = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
                        dump.setEventHandler {
                            log(gpu.saveLastFrame(to: frameURL)
                                ? "Custom GPU: frame saved to \(frameURL.path)"
                                : "Custom GPU: no frame to save")
                        }
                        dump.resume()
                        signalSources.append(dump)
                        if instance.settings.customGPUOnly {
                            vmWindow.showFrames(from: gpu)
                            customGPUObjects = [gpu]
                        } else {
                            let gpuWindow = CustomGPUWindow(
                                title: "Custom virtio-gpu — \(instanceName)", gpu: gpu)
                            gpuWindow.show()
                            customGPUObjects = [gpu, gpuWindow]
                        }
                    } else {
                        log("customGPU needs macOS 27; ignored")
                    }
                }
                vmWindow.start(
                    with: try VMConfig.build(for: instance, customDevices: customDevices),
                    retina: instance.settings.retina)
            } catch {
                log("Error: \(error.localizedDescription)")
                vmWindow.setStatus(error.localizedDescription)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if readyToQuit || !vmWindow.isRunning { return .terminateNow }
        vmWindow.requestShutdown()
        return .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Ctrl-C in the terminal that ran `make run` shuts the guest down instead of killing it.
    private func handleTerminationSignals() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: Menu

    private func makeMenu() -> NSMenu {
        let main = NSMenu()

        let app = NSMenu()
        app.addItem(withTitle: "Hide", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenu: app, title: "Multipass Desktop PoC")

        let machine = NSMenu(title: "Virtual Machine")
        machine.addItem(withTitle: "Pause", action: #selector(togglePause(_:)), keyEquivalent: "")
        machine.addItem(.separator())
        machine.addItem(withTitle: "Shut Down Guest", action: #selector(shutDown(_:)), keyEquivalent: "")
        machine.addItem(withTitle: "Force Stop", action: #selector(forceStop(_:)), keyEquivalent: "")
        machine.addItem(.separator())
        machine.addItem(withTitle: "Ping Guest Agent", action: #selector(pingGuest(_:)), keyEquivalent: "")
        main.addItem(submenu: machine, title: "Virtual Machine")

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
}

extension NSMenu {
    fileprivate func addItem(submenu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        addItem(item)
    }
}

let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
let delegate = AppDelegate(instanceName: arguments.first ?? "default")
let application = NSApplication.shared
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
