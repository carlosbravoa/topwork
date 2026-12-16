import AppKit
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

/// A Linux program of a virtual machine, as the guest's menu lists it.
struct LinuxProgram: Identifiable, Equatable {
    let name: String
    let command: String
    let iconURL: URL?
    /// The MIME types the program says it opens.
    var types: [String] = []
    var id: String { name }
}

/// The programs of a virtual machine: read from the list its process keeps in the instance
/// directory (see `LinuxApps.refreshPrograms`), opened in Mac windows, and turned into
/// small launcher apps for Spotlight, Launchpad and the Dock.
enum ProgramStore {
    static func load(_ instance: Instance) -> [LinuxProgram] {
        let directory = LinuxApps.cacheURL(instance)
        guard let text = try? String(
            contentsOf: directory.appendingPathComponent("programs.tsv"), encoding: .utf8)
        else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 2 else { return nil }
            let icon = fields.count > 2 && !fields[2].isEmpty ? directory.appendingPathComponent(fields[2]) : nil
            let types = fields.count > 3 ? fields[3].split(separator: ";").map(String.init) : []
            return LinuxProgram(name: fields[0], command: fields[1], iconURL: icon, types: types)
        }
    }

    static func listDate(_ instance: Instance) -> Date? {
        let url = LinuxApps.cacheURL(instance).appendingPathComponent("programs.tsv")
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Opens the program in a Mac window, through its launcher app, which then stands for
    /// it in the Dock. A stopped machine is started for it, without its desktop window.
    static func open(_ program: LinuxProgram, on instance: Instance) throws {
        if VMLauncher.helperURL != nil {
            // Made again each time: it is small, and so follows a moved Topwork or a new icon.
            let app = try makeLauncher(program, instance, in: runningLauncherDirectory(instance))
            let configuration = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
                if let error { log("Could not open \(program.name): \(error.localizedDescription)") }
            }
            return
        }
        // Not running from the assembled bundle: no launcher program, so no Dock icon.
        try LinuxApps.post("open \(program.command)", to: instance)
        if InstanceStore.runningPID(instance.name) == nil {
            try InstanceStore.growDiskIfNeeded(instance)
            try VMLauncher.start(instance.name, programsOnly: true)
        }
    }

    /// Launchers the manager opens programs through, apart from those the user asked for
    /// in Applications. One folder per machine, so each can be named after the program alone.
    static func runningLauncherDirectory(_ instance: Instance) -> URL {
        LinuxApps.cacheURL(instance).appendingPathComponent("launchers", isDirectory: true)
    }

    /// Topwork.app, also when the code runs in the helper app of a virtual machine.
    static var appURL: URL {
        let bundle = Bundle.main.bundleURL
        return bundle.lastPathComponent == VMLauncher.helperName
            ? bundle.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            : bundle
    }

    /// The launchers are made and removed one virtual machine at a time, in the order of the
    /// requests: the settings are read when the work starts, so the last change counts.
    private static let launcherQueue = DispatchQueue(label: "topwork.launchers", qos: .utility)

    /// Brings the launchers of a virtual machine in line with its settings. With
    /// `leavingApplications` the launchers in Applications are removed: the setting was just
    /// switched off. Otherwise those the user added one by one are kept.
    static func syncLaunchers(_ name: String, leavingApplications: Bool = false) {
        launcherQueue.async { syncLaunchersNow(name, leavingApplications: leavingApplications) }
    }

    static func syncLaunchersNow(_ name: String, leavingApplications: Bool = false) {
        let config = Instance.supportDirectory.appendingPathComponent("\(name)/config.json")
        guard FileManager.default.fileExists(atPath: config.path), let instance = try? Instance.load(name: name)
        else { return }
        syncOpenWith(instance)
        if instance.settings.appsInApplications {
            syncApplications(instance)
        } else if leavingApplications {
            removeFromApplications(instance)
        }
    }

    /// Every virtual machine, when the manager starts: one that ended without notice leaves
    /// launchers, and Topwork may have moved.
    static func syncAllLaunchers() {
        for name in InstanceStore.names() { syncLaunchers(name) }
    }

    private static func info(of app: URL) -> NSDictionary? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
    }

    private static func isOpen(_ info: NSDictionary) -> Bool {
        guard let identifier = info["CFBundleIdentifier"] as? String else { return false }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
    }

    private static func bundles(in directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "app" }
    }

    private static func isCurrent(_ app: URL, _ program: LinuxProgram, _ instance: Instance, inApplications: Bool) -> Bool {
        guard let info = info(of: app) else { return false }
        let hasTypes = !((info["CFBundleDocumentTypes"] as? [Any]) ?? []).isEmpty
        return info["TopworkCommand"] as? String == program.command
            && info["TopworkApp"] as? String == appURL.path
            && info["CFBundleDisplayName"] as? String == displayName(program, instance, inApplications: inApplications)
            && hasTypes != inApplications
    }

    /// Open With of the Finder lists the apps whose launchers carry kinds of file. These
    /// launchers are in the virtual machine's own folder and exist while the setting is on,
    /// also when the virtual machine is stopped: a file opened with one starts it.
    private static func syncOpenWith(_ instance: Instance) {
        let files = FileManager.default
        let directory = runningLauncherDirectory(instance)
        guard instance.settings.appsInOpenWith else {
            if InstanceStore.runningPID(instance.name) == nil {
                try? files.removeItem(at: directory)
                return
            }
            // A launcher without kinds of file only stands for an app opened by the manager.
            for app in bundles(in: directory) {
                guard let info = info(of: app), !((info["CFBundleDocumentTypes"] as? [Any]) ?? []).isEmpty,
                    !isOpen(info)
                else { continue }
                try? files.removeItem(at: app)
            }
            return
        }
        guard files.fileExists(atPath: appURL.appendingPathComponent("Contents/Helpers/TopworkLauncher").path)
        else { return }
        let listed = load(instance)
        guard !listed.isEmpty else { return }
        var wanted: Set<String> = []
        var made = 0
        for program in listed where !documentTypes(program).isEmpty {
            let app = runningLauncherURL(program, instance)
            wanted.insert(app.lastPathComponent)
            if isCurrent(app, program, instance, inApplications: false) { continue }
            if (try? makeLauncher(program, instance, in: directory)) != nil { made += 1 }
        }
        // Launchers of apps that are no longer listed, or that open no kind of file.
        for app in bundles(in: directory) where !wanted.contains(app.lastPathComponent) {
            guard let info = info(of: app), !isOpen(info) else { continue }
            try? files.removeItem(at: app)
        }
        if made > 0 { log("Open With: \(made) launchers of \(instance.name) registered") }
    }

    /// A launcher of every listed app in `~/Applications/Topwork`, and none of apps that are
    /// no longer listed.
    private static func syncApplications(_ instance: Instance) {
        let listed = load(instance)
        guard !listed.isEmpty else { return }
        var made = 0
        for program in listed
        where !isCurrent(launcherURL(program, instance), program, instance, inApplications: true) {
            if (try? makeLauncher(program, instance)) != nil { made += 1 }
        }
        let wanted = Set(listed.map { launcherURL($0, instance).lastPathComponent })
        for app in launchersInApplications(instance) where !wanted.contains(app.lastPathComponent) {
            try? FileManager.default.removeItem(at: app)
        }
        if made > 0 { log("Applications: \(made) launchers of \(instance.name) made") }
    }

    static func launchersInApplications(_ instance: Instance) -> [URL] {
        bundles(in: launcherDirectory).filter { info(of: $0)?["TopworkVM"] as? String == instance.name }
    }

    static func removeFromApplications(_ instance: Instance) {
        for app in launchersInApplications(instance) { try? FileManager.default.removeItem(at: app) }
        // The folder goes with its last launcher.
        let left = try? FileManager.default.contentsOfDirectory(atPath: launcherDirectory.path)
        if let left, left.allSatisfy({ $0 == ".DS_Store" }) {
            try? FileManager.default.removeItem(at: launcherDirectory)
        }
    }

    private static var severalMachines: Bool {
        let files = FileManager.default
        let found = (try? files.contentsOfDirectory(at: Instance.supportDirectory, includingPropertiesForKeys: nil)) ?? []
        return found.filter { files.fileExists(atPath: $0.appendingPathComponent("config.json").path) }.count > 1
    }

    /// The name the Finder and the Dock show. With several virtual machines the name of
    /// the virtual machine is part of it: the same app may exist in each.
    private static func displayName(_ program: LinuxProgram, _ instance: Instance, inApplications: Bool) -> String {
        inApplications || severalMachines ? "\(program.name) (\(instance.name))" : program.name
    }

    private static func runningLauncherURL(_ program: LinuxProgram, _ instance: Instance) -> URL {
        runningLauncherDirectory(instance).appendingPathComponent(
            launcherURL(program, instance).lastPathComponent.replacingOccurrences(of: " (\(instance.name))", with: ""))
    }

    static func launcherIdentifier(_ program: LinuxProgram, _ instance: Instance) -> String {
        "cl.brv.topwork.launcher."
            + "\(instance.name)-\(program.name)".unicodeScalars.map {
                CharacterSet.alphanumerics.contains($0) && $0.isASCII ? String($0) : "-"
            }.joined()
    }

    /// The Linux icon as PNG on a square canvas, a little smaller than the canvas: Mac
    /// icons leave a margin, and one that fills its square looks too big next to them.
    private static func macIcon(_ image: NSImage, pixels: Int) -> Data? {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        let side = CGFloat(pixels) * 0.82
        let size = image.size
        let scale = size.width > 0 && size.height > 0 ? min(side / size.width, side / size.height) : 1
        let drawn = NSSize(width: size.width * scale, height: size.height * scale)
        image.draw(in: NSRect(
            x: (CGFloat(pixels) - drawn.width) / 2, y: (CGFloat(pixels) - drawn.height) / 2,
            width: drawn.width, height: drawn.height))
        drawBadge(canvas: CGFloat(pixels))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }

    /// The penguin of Topwork's own icon (scripts/make-icon.swift), on a disc in the icon's
    /// colours, in the lower right corner: it marks a program that runs in a virtual machine.
    private static func drawBadge(canvas: CGFloat) {
        let diameter = canvas * 0.36
        let disc = NSRect(x: canvas - diameter - canvas * 0.04, y: canvas * 0.04, width: diameter, height: diameter)
        let outline = NSBezierPath(ovalIn: disc.insetBy(dx: -canvas * 0.012, dy: -canvas * 0.012))
        NSColor.white.setFill()
        outline.fill()
        NSGradient(
            starting: NSColor(calibratedRed: 0.93, green: 0.35, blue: 0.16, alpha: 1),
            ending: NSColor(calibratedRed: 0.47, green: 0.13, blue: 0.33, alpha: 1))?
            .draw(in: NSBezierPath(ovalIn: disc), angle: -70)

        // The penguin's measures are those of the app icon, where it stands around
        // (0.5, 0.549) on a canvas of 1 and is 0.21 high; here it fills 0.66 of the disc.
        let scale = diameter * 0.66 / 0.21
        var place = AffineTransform(translationByX: disc.midX, byY: disc.midY)
        place.scale(scale)
        place.translate(x: -0.5, y: -0.549)
        func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSBezierPath {
            let path = NSBezierPath(ovalIn: NSRect(x: x, y: y, width: w, height: h))
            path.transform(using: place)
            return path
        }
        NSColor.white.setFill()
        oval(0.468, 0.444, 0.030, 0.016).fill()  // feet
        oval(0.502, 0.444, 0.030, 0.016).fill()
        oval(0.440, 0.452, 0.120, 0.150).fill()  // body
        oval(0.458, 0.570, 0.084, 0.084).fill()  // head
        for side in [CGFloat(-1), 1] {  // flippers
            let flipper = NSBezierPath(ovalIn: NSRect(x: -0.014, y: -0.045, width: 0.028, height: 0.090))
            var turn = AffineTransform(translationByX: 0.5 + side * 0.062, byY: 0.530)
            turn.rotate(byDegrees: side * 20)
            flipper.transform(using: turn)
            flipper.transform(using: place)
            flipper.fill()
        }
        NSColor(calibratedRed: 0.36, green: 0.10, blue: 0.27, alpha: 1).setFill()
        oval(0.464, 0.462, 0.072, 0.112).fill()  // belly
        oval(0.478, 0.616, 0.013, 0.013).fill()  // eyes
        oval(0.509, 0.616, 0.013, 0.013).fill()
        let beak = NSBezierPath()
        beak.move(to: NSPoint(x: 0.486, y: 0.604))
        beak.line(to: NSPoint(x: 0.514, y: 0.604))
        beak.line(to: NSPoint(x: 0.500, y: 0.584))
        beak.close()
        beak.transform(using: place)
        beak.fill()
    }

    /// An icon file: a header and one entry per size, each a type, a length and a PNG.
    private static func icns(_ entries: [(type: String, png: Data)]) -> Data {
        func number(_ value: Int) -> Data {
            Data([UInt8(value >> 24 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)])
        }
        var body = Data()
        for entry in entries {
            body.append(Data(entry.type.utf8))
            body.append(number(entry.png.count + 8))
            body.append(entry.png)
        }
        return Data("icns".utf8) + number(body.count + 8) + body
    }

    private static func documentTypes(_ program: LinuxProgram) -> [[String: Any]] {
        var identifiers: [String] = []
        for type in program.types {
            guard let found = UTType(mimeType: type), !found.isDynamic,
                !identifiers.contains(found.identifier)
            else { continue }
            identifiers.append(found.identifier)
        }
        guard !identifiers.isEmpty else { return [] }
        return [[
            "CFBundleTypeName": "Files \(program.name) opens",
            "CFBundleTypeRole": "Editor",
            "LSHandlerRank": "Alternate",
            "LSItemContentTypes": identifiers,
        ]]
    }

    /// Makes the launchers in `~/Applications/Topwork` again that an earlier version of
    /// Topwork made, or this one from another place: their identifier or the path to
    /// Topwork they carry is no longer current. Launchers of virtual machines that no
    /// longer exist, and of programs that are no longer listed, are left as they are.
    static func refreshLaunchers() {
        let files = FileManager.default
        guard VMLauncher.helperURL != nil,
            let apps = try? files.contentsOfDirectory(at: launcherDirectory, includingPropertiesForKeys: nil)
        else { return }
        var machines: [String: (Instance, [LinuxProgram])] = [:]
        for app in apps where app.pathExtension == "app" {
            guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
                let machine = info["TopworkVM"] as? String, let command = info["TopworkCommand"] as? String,
                let identifier = info["CFBundleIdentifier"] as? String
            else { continue }
            // Launchers in Applications carry no kinds of file since 2026-12-09.
            let current = identifier.hasPrefix("cl.brv.topwork.launcher.")
                && info["TopworkApp"] as? String == Bundle.main.bundlePath
                && ((info["CFBundleDocumentTypes"] as? [Any]) ?? []).isEmpty
            if current { continue }
            if machines[machine] == nil {
                guard files.fileExists(atPath: Instance.supportDirectory.appendingPathComponent(machine).path),
                    let instance = try? Instance.load(name: machine)
                else { continue }
                machines[machine] = (instance, load(instance))
            }
            guard let (instance, programs) = machines[machine],
                let program = programs.first(where: { $0.command == command && launcherURL($0, instance) == app })
                    ?? programs.first(where: { launcherURL($0, instance) == app })
            else { continue }
            if (try? makeLauncher(program, instance)) != nil {
                log("Launcher made again: \(app.lastPathComponent)")
            }
        }
    }

    static var launcherDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Topwork", isDirectory: true)
    }

    static func launcherURL(_ program: LinuxProgram, _ instance: Instance) -> URL {
        let safe = program.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return launcherDirectory.appendingPathComponent("\(safe) (\(instance.name)).app", isDirectory: true)
    }

    /// A small app that stands for the program on the Mac: Spotlight, Launchpad and the
    /// Dock find it in `~/Applications/Topwork`, the Finder offers it for the program's
    /// kinds of file, and while the program runs it is its icon in the Dock. It holds a
    /// small program that passes requests on to Topwork, and the program's icon.
    @discardableResult
    static func makeLauncher(_ program: LinuxProgram, _ instance: Instance, in directory: URL? = nil) throws -> URL {
        let files = FileManager.default
        var app = launcherURL(program, instance)
        if let directory {
            app = directory.appendingPathComponent(app.lastPathComponent.replacingOccurrences(of: " (\(instance.name))", with: ""))
        }
        // A launcher that is running is left alone: opening it again reaches that one.
        let identifier = launcherIdentifier(program, instance)
        if files.fileExists(atPath: app.path),
            !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
        { return app }
        // The bundle is made in a folder beside its place and moved there when it is
        // complete and signed. Two processes may make the same launcher at the same time
        // (the virtual machine for Open With, the manager for a click); written in place,
        // one removed the files the other was writing, and the launcher did not open.
        let place = app
        let staging = place.deletingLastPathComponent().appendingPathComponent(
            ".making-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: staging) }
        app = staging.appendingPathComponent(place.lastPathComponent, isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try files.createDirectory(at: macOS, withIntermediateDirectories: true)
        try files.createDirectory(at: resources, withIntermediateDirectories: true)

        // The launcher's program is a copy of the small one Topwork carries: it takes the
        // files the Finder hands over, which a script cannot.
        let stub = appURL.appendingPathComponent("Contents/Helpers/TopworkLauncher")
        guard files.fileExists(atPath: stub.path) else {
            throw TopworkError("This copy of Topwork has no launcher program (Contents/Helpers/TopworkLauncher).")
        }
        try files.copyItem(at: stub, to: macOS.appendingPathComponent("launch"))

        let info: [String: Any] = [
            "CFBundleExecutable": "launch",
            "CFBundleIdentifier": identifier,
            "CFBundleName": program.name,
            "CFBundleDisplayName": displayName(program, instance, inApplications: directory == nil),
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleIconFile": "icon",
            "NSHighResolutionCapable": true,
            "TopworkVM": instance.name,
            "TopworkCommand": program.command,
            "TopworkApp": appURL.path,
            // The kinds of file the Linux program says it opens, so the Finder offers it under
            // Open With. "Alternate": it never takes a kind of file away from a Mac program.
            // Only with the setting, and only the launchers outside Applications (syncOpenWith).
            "CFBundleDocumentTypes": directory != nil && instance.settings.appsInOpenWith
                ? documentTypes(program) : [],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        if let url = program.iconURL, let image = NSImage(contentsOf: url) {
            // As an icon file for the Finder, the Dock and Launchpad, and as a picture the
            // launcher sets on itself when it runs.
            if let large = macIcon(image, pixels: 512), let small = macIcon(image, pixels: 256) {
                try? large.write(to: resources.appendingPathComponent("icon.png"))
                try? icns([("ic08", small), ("ic09", large)]).write(to: resources.appendingPathComponent("icon.icns"))
            }
        }
        // The copied program carries Topwork's signature, which does not cover this bundle
        // (its Info.plist and icon): macOS then calls the launcher damaged. The whole bundle
        // is signed here, ad hoc, which is enough for an app made on this Mac.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", app.path]
        sign.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        sign.standardError = errors
        try sign.run()
        let said = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else {
            throw TopworkError("The launcher of \(program.name) could not be signed: \(said.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        try? files.removeItem(at: place)
        do {
            try files.moveItem(at: app, to: place)
        } catch {
            // Another process put its copy there in the same moment: that one is used.
            guard files.fileExists(atPath: place.path) else { throw error }
        }
        LSRegisterURL(place as CFURL, true)
        return place
    }
}

/// Gives a running virtual machine its program support: the part in Ubuntu that starts
/// programs for the Mac. It runs the app's own setup script, which reaches Ubuntu over SSH
/// with the key the machine was created with, builds the compositor there and starts the
/// service. A few minutes the first time; safe to run again.
/// The files of program support that the app carries (guest/programs), and what is needed
/// to compare them with those installed in a virtual machine.
enum ProgramSupport {
    /// In the order of the runner's SUPPORT_FILES (guest/programs/programs-runner.py).
    static let files = [
        "install-audio.sh", "install-auth.sh", "install-base.sh", "install-display.sh", "install-host.sh", "install.sh", "programs-auth.py", "programs-keyring.py", "programs-notify.py", "programs-runner.py",
        "wdcomp-gpu.patch",
    ]

    static var directory: URL? {
        // The VM helper app is nested in the main app, which holds the guest files.
        let candidates = [
            Bundle.main.resourceURL,
            Bundle.main.bundleURL.appendingPathComponent("../../Resources").standardizedFileURL,
        ]
        return candidates.compactMap { $0?.appendingPathComponent("guest/programs") }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("programs-runner.py").path) }
    }

    /// The hash the runner answers to `version` when it has the same files.
    static var version: String? {
        guard let directory else { return nil }
        var hasher = SHA256()
        for file in files {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(file)) else { return nil }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The files as a tar archive, for the runner's `update` request.
    static func archive() -> Data? {
        guard let directory else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-C", directory.path, "--no-xattrs", "-cf", "-"] + files
        process.environment = ["COPYFILE_DISABLE": "1"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 && !data.isEmpty ? data : nil
    }
}

enum ProgramSetup {
    static var script: URL? {
        let url = Bundle.main.resourceURL?.appendingPathComponent("scripts/programs-setup.sh")
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// Runs the setup and answers nil when the service is up, or what went wrong.
    static func run(_ instance: Instance) -> String? {
        var problem: String?
        // A new virtual machine restarts once shortly after its first start, which cuts the
        // connection; the setup picks up where it was when run again.
        for attempt in 1...3 {
            var lost = false
            problem = runOnce(instance, connectionLost: &lost)
            if problem == nil || !lost || attempt == 3 { break }
            Thread.sleep(forTimeInterval: 20)
        }
        return problem
    }

    private static func runOnce(_ instance: Instance, connectionLost: inout Bool) -> String? {
        guard let script else { return "This copy of Topwork does not carry the setup files." }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, instance.name]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return error.localizedDescription }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        let lines = output.split(separator: "\n").map(String.init)
        if process.terminationStatus == 0, lines.last == "active" {
            try? LinuxApps.post("programs", to: instance)
            return nil
        }
        connectionLost = process.terminationStatus == 255 && !output.contains("Permission denied")
        if output.contains("Permission denied") {
            return "Ubuntu did not accept the Mac's SSH key. The virtual machine was created without one in ~/.ssh."
        }
        return lines.suffix(3).joined(separator: " ").isEmpty
            ? "The setup ended with status \(process.terminationStatus)." : lines.suffix(3).joined(separator: " ")
    }
}

/// The manager's list of a virtual machine's Linux programs.
struct ProgramsSection: View {
    @ObservedObject var model: ManagerModel
    let item: VMItem
    private var programs: [LinuxProgram] { model.programs[item.id] ?? [] }
    private var message: String? { model.programsMessage[item.id] }
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        Section("Apps") {
            if programs.isEmpty {
                if item.isRunning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading the list of apps…")
                    }
                    if model.programsSetup.contains(item.id) {
                        Text("Setting up app support in Ubuntu. The first time this takes a few minutes.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text(message ?? "Ubuntu is asked for it when it has started. If nothing appears after a minute, the virtual machine has no app support yet.")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Set Up Apps") { model.setUpPrograms(item.id) }
                        }
                    }
                } else {
                    Text("Start the virtual machine once to list its apps.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 10) {
                    ForEach(programs) { program in
                        Button { open(program) } label: {
                            VStack(spacing: 4) {
                                ProgramIcon(url: program.iconURL).frame(width: 44, height: 44)
                                Text(program.name)
                                    .font(.caption).multilineTextAlignment(.center).lineLimit(2)
                                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .top)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(program.command)
                        .contextMenu {
                            Button("Open") { open(program) }
                            if !item.instance.settings.appsInApplications {
                                if FileManager.default.fileExists(atPath: launcher(program).path) {
                                    Button("Remove from Applications") { removeLauncher(program) }
                                } else {
                                    Button("Add to Applications") { addLauncher(program) }
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
                Picker("Shut down when no app is open", selection: idleMinutes) {
                    Text("Never").tag(0)
                    Text("After 5 minutes").tag(5)
                    Text("After 15 minutes").tag(15)
                    Text("After 30 minutes").tag(30)
                    Text("After 1 hour").tag(60)
                }
                Text(message ?? "Each opens in its own Mac window. A stopped virtual machine starts in Apps-only mode and then keeps running so the next app opens at once.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Show the apps in the Applications folder of the Mac", isOn: inApplications)
            Toggle("Offer the apps under Open With in the Finder", isOn: inOpenWith)
            Text("The Applications folder makes the apps available in Spotlight and in the Apps list of the Mac. An app or a file opened from the Mac starts the virtual machine if it is stopped.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { model.reloadPrograms(item.instance) }
        .onReceive(timer) { _ in model.reloadPrograms(item.instance) }
    }

    /// Applies to a machine that runs without its desktop window; read again by a running one.
    private var idleMinutes: Binding<Int> {
        Binding(
            get: { item.instance.settings.programsIdleMinutes },
            set: { value in model.update(item.id) { $0.programsIdleMinutes = value } })
    }

    private var inApplications: Binding<Bool> {
        Binding(
            get: { item.instance.settings.appsInApplications },
            set: { on in
                model.update(item.id) { $0.appsInApplications = on }
                ProgramStore.syncLaunchers(item.id, leavingApplications: !on)
            })
    }

    private var inOpenWith: Binding<Bool> {
        Binding(
            get: { item.instance.settings.appsInOpenWith },
            set: { on in
                model.update(item.id) { $0.appsInOpenWith = on }
                ProgramStore.syncLaunchers(item.id)
            })
    }

    private func launcher(_ program: LinuxProgram) -> URL { ProgramStore.launcherURL(program, item.instance) }

    private func removeLauncher(_ program: LinuxProgram) {
        do {
            try FileManager.default.removeItem(at: launcher(program))
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private func open(_ program: LinuxProgram) {
        // Icons invite a double click; the second click is not a second window.
        if let last = model.lastOpened, last.name == program.name, Date().timeIntervalSince(last.date) < 1.5 { return }
        model.lastOpened = (program.name, Date())
        do {
            try ProgramStore.open(program, on: item.instance)
            model.programsMessage[item.id] =
                item.isRunning ? nil : "Starting the virtual machine for \(program.name)…"
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private func addLauncher(_ program: LinuxProgram) {
        do {
            let url = try ProgramStore.makeLauncher(program, item.instance)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}

private struct ProgramIcon: View {
    let url: URL?

    var body: some View {
        if let url, let image = NSImage(contentsOf: url) {
            Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: "app.dashed").resizable().aspectRatio(contentMode: .fit)
                .foregroundStyle(.secondary)
        }
    }
}
