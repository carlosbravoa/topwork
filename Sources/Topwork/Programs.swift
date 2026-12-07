import AppKit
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

    /// Opens the program in a Mac window. A stopped machine is started for it, without its
    /// desktop window; its process takes the request when it is up.
    static func open(_ command: String, on instance: Instance) throws {
        try command.write(
            to: LinuxApps.requestURL(instance), atomically: true, encoding: .utf8, prefix: "open ")
        if InstanceStore.runningPID(instance.name) == nil {
            try InstanceStore.growDiskIfNeeded(instance)
            try VMLauncher.start(instance.name, programsOnly: true)
        }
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

    static var launcherDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Topwork", isDirectory: true)
    }

    static func launcherURL(_ program: LinuxProgram, _ instance: Instance) -> URL {
        let safe = program.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return launcherDirectory.appendingPathComponent("\(safe) (\(instance.name)).app", isDirectory: true)
    }

    /// A small app in `~/Applications/Topwork` that opens the program: Spotlight, Launchpad
    /// and the Dock find it there. It holds a small program that passes the request (and
    /// files opened with it) on to Topwork, and the program's icon.
    @discardableResult
    static func makeLauncher(_ program: LinuxProgram, _ instance: Instance) throws -> URL {
        let files = FileManager.default
        let app = launcherURL(program, instance)
        try? files.removeItem(at: app)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try files.createDirectory(at: macOS, withIntermediateDirectories: true)

        // The launcher's program is a copy of the small one Topwork carries: it takes the
        // files the Finder hands over, which a script cannot.
        let stub = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/TopworkLauncher")
        guard files.fileExists(atPath: stub.path) else {
            throw PoCError("This copy of Topwork has no launcher program (Contents/Helpers/TopworkLauncher).")
        }
        try files.copyItem(at: stub, to: macOS.appendingPathComponent("launch"))

        let identifier = "io.github.carlosbravoa.topwork.launcher."
            + "\(instance.name)-\(program.name)".unicodeScalars.map {
                CharacterSet.alphanumerics.contains($0) && $0.isASCII ? String($0) : "-"
            }.joined()
        let info: [String: Any] = [
            "CFBundleExecutable": "launch",
            "CFBundleIdentifier": identifier,
            "CFBundleName": program.name,
            "CFBundleDisplayName": program.name,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleInfoDictionaryVersion": "6.0",
            // The launcher only passes the request on; the windows belong to the machine's process.
            "LSUIElement": true,
            "TopworkVM": instance.name,
            "TopworkCommand": program.command,
            "TopworkApp": Bundle.main.bundlePath,
            // The kinds of file the Linux program says it opens, so the Finder offers it under
            // Open With. "Alternate": it never takes a kind of file away from a Mac program.
            "CFBundleDocumentTypes": documentTypes(program),
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        if let url = program.iconURL, let image = NSImage(contentsOf: url) {
            NSWorkspace.shared.setIcon(image, forFile: app.path)
        }
        LSRegisterURL(app as CFURL, true)
        return app
    }
}

extension String {
    fileprivate func write(to url: URL, atomically: Bool, encoding: String.Encoding, prefix: String) throws {
        try (prefix + self).write(to: url, atomically: atomically, encoding: encoding)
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
        Section("Programs") {
            if programs.isEmpty {
                Text(
                    item.isRunning
                        ? "No list yet. The virtual machine needs Topwork's program support (scripts/apps-setup.sh) and a moment after it starts."
                        : "Start the virtual machine once to list its programs."
                )
                .font(.caption).foregroundStyle(.secondary)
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
                            Button("Add to Applications") { addLauncher(program) }
                        }
                    }
                }
                .padding(.vertical, 4)
                Picker("Shut down when no program is open", selection: idleMinutes) {
                    Text("Never").tag(0)
                    Text("After 5 minutes").tag(5)
                    Text("After 15 minutes").tag(15)
                    Text("After 30 minutes").tag(30)
                    Text("After 1 hour").tag(60)
                }
                HStack {
                    Text(message ?? "Each opens in its own Mac window. The virtual machine starts if it is stopped, without its desktop, and then keeps running so the next program opens at once.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Add All to Applications") { addAllLaunchers() }
                }
            }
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

    private func open(_ program: LinuxProgram) {
        // Icons invite a double click; the second click is not a second window.
        if let last = model.lastOpened, last.name == program.name, Date().timeIntervalSince(last.date) < 1.5 { return }
        model.lastOpened = (program.name, Date())
        do {
            try ProgramStore.open(program.command, on: item.instance)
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

    private func addAllLaunchers() {
        do {
            for program in programs { try ProgramStore.makeLauncher(program, item.instance) }
            model.programsMessage[item.id] = "\(programs.count) launchers are in Applications/Topwork in your home folder."
            NSWorkspace.shared.open(ProgramStore.launcherDirectory)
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
