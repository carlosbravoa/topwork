import AppKit

// The program inside every launcher app that Topwork makes for a Linux program. It is
// what the Mac sees of that program: its icon in the Dock and in the application
// switcher while the program runs, and the thing files are opened with from the Finder.
// The program's windows belong to the virtual machine's process, which has no Dock icon
// of its own while it only shows programs; this one tells it what to do:
//
//   launch   on start, and for every file opened with it later
//   raise    when it is clicked in the Dock or chosen in the application switcher
//   quit     when it is asked to quit: the program's windows are asked to close
//
// The machine's process ends this one (SIGTERM) when the program has gone.
//
// The launcher's Info.plist says what it stands for: `TopworkVM`, `TopworkCommand`, and
// `TopworkApp`, the place Topwork was in when the launcher was made.

final class Launcher: NSObject, NSApplicationDelegate {
    private let info = Bundle.main.infoDictionary ?? [:]
    private var machine: String { info["TopworkVM"] as? String ?? "" }
    private var files: [URL] = []
    private var launched = false
    private var started = Date()
    private var sawMachine = false
    private var quitting = false

    private var instanceDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Topwork/\(machine)", isDirectory: true)
    }

    /// The process of the virtual machine, if it runs.
    private var machineProcess: pid_t? {
        guard let text = try? String(contentsOf: instanceDirectory.appendingPathComponent("vm.pid"), encoding: .utf8),
            let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), kill(pid, 0) == 0
        else { return nil }
        return pid
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        files += urls.filter(\.isFileURL)
        // Files opened with it while it runs: another launch, with them.
        if launched { launch() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = Bundle.main.url(forResource: "icon", withExtension: "png").flatMap(NSImage.init(contentsOf:)) {
            NSApp.applicationIconImage = icon
        }
        // Files of the same double click arrive around this moment; a short wait takes them all.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.launched = true
            self.launch()
        }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.watchMachine() }
    }

    /// Leaves when the machine has gone without saying so, or never came.
    private func watchMachine() {
        if machineProcess != nil {
            sawMachine = true
        } else if sawMachine || Date().timeIntervalSince(started) > 240 {
            exit(0)
        }
    }

    private func launch() {
        guard !machine.isEmpty, let command = info["TopworkCommand"] as? String else {
            fail("This launcher does not say which program to open.")
        }
        let places = [
            info["TopworkApp"] as? String, "/Applications/Topwork.app",
            NSHomeDirectory() + "/Applications/Topwork.app",
        ].compactMap { $0 }.map { $0 + "/Contents/MacOS/Topwork" }
        guard let topwork = places.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            fail("Topwork was not found. This launcher needs the Topwork app.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: topwork)
        process.arguments = ["--apps", machine, "launch", "\(getpid())", command] + files.map(\.path)
        files = []
        started = Date()
        do {
            try process.run()
        } catch {
            fail(error.localizedDescription)
        }
        yieldToMachine()
    }

    /// Lets the machine's process come to the front with the program's windows.
    private func yieldToMachine() {
        guard let pid = machineProcess, let app = NSRunningApplication(processIdentifier: pid) else { return }
        if #available(macOS 14.0, *) { NSApp.yieldActivation(to: app) }
    }

    private func post(_ request: String) {
        let directory = instanceDirectory.appendingPathComponent("apps-requests", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = String(format: "%.6f-%d-%@", Date().timeIntervalSince1970, getpid(), UUID().uuidString)
        // Under a hidden name first, then renamed: the reader must never see half of it, nor
        // the temporary file of an atomic write (it would take the request twice).
        let hidden = directory.appendingPathComponent("." + name)
        guard (try? request.write(to: hidden, atomically: false, encoding: .utf8)) != nil else { return }
        try? FileManager.default.moveItem(at: hidden, to: directory.appendingPathComponent(name))
    }

    /// Chosen in the Dock or the application switcher: the program's windows come forward.
    func applicationDidBecomeActive(_ notification: Notification) {
        guard launched, machineProcess != nil else { return }
        yieldToMachine()
        post("raise\t\(getpid())")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard launched else { return false }
        if machineProcess != nil {
            yieldToMachine()
            post("raise\t\(getpid())")
        } else {
            launch()
        }
        return false
    }

    /// Quit (from the Dock): the program is asked to close its windows, and may ask about
    /// unsaved work first. The machine's process ends this one when the program has gone;
    /// if it has not after a while, this leaves anyway and the windows stay.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard machineProcess != nil, !quitting else { return .terminateNow }
        quitting = true
        post("quit\t\(getpid())")
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    private func fail(_ text: String) -> Never {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "The program could not be opened"
        alert.informativeText = text
        alert.runModal()
        exit(1)
    }
}

let application = NSApplication.shared
let launcher = Launcher()
application.delegate = launcher
application.setActivationPolicy(.regular)
application.run()
