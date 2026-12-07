import AppKit

// The program inside every launcher app that Topwork makes for a Linux program
// (`~/Applications/Topwork/<program> (<machine>).app`). It is a real Mac program, not a
// script, because files opened with it from the Finder arrive as an event that only a
// program can take. It passes the request on to Topwork and ends; the windows belong to
// the virtual machine's process.
//
// The launcher's Info.plist says what to open: `TopworkVM`, `TopworkCommand`, and
// `TopworkApp`, the place Topwork was in when the launcher was made.

final class Launcher: NSObject, NSApplicationDelegate {
    private var files: [URL] = []
    private var sent = false

    func application(_ application: NSApplication, open urls: [URL]) {
        files += urls.filter(\.isFileURL)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Files of the same double click arrive around this moment; a short wait takes them all.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.send() }
    }

    private func send() {
        guard !sent else { return }
        sent = true
        let info = Bundle.main.infoDictionary ?? [:]
        guard let machine = info["TopworkVM"] as? String, let command = info["TopworkCommand"] as? String else {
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
        process.arguments = files.isEmpty
            ? ["--apps", machine, "open", command]
            : ["--apps", machine, "openfiles", command] + files.map(\.path)
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            fail(error.localizedDescription)
        }
        exit(0)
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
application.setActivationPolicy(.accessory)
application.run()
