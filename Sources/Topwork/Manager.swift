import AppKit
import SwiftUI

/// The manager: a window that lists the virtual machines and lets the user create, configure,
/// start and stop them. Each running VM is a separate process (see `VMLauncher`), so the
/// manager can be closed without stopping anything.

// MARK: Model

struct VMItem: Identifiable, Equatable {
    var instance: Instance
    var pid: pid_t?
    /// Whether the running machine shows its desktop's window (or only its programs).
    var desktopShown = false
    /// Whether Ubuntu answers: its programs can be opened.
    var ready = false
    /// "Stopped", "Starting…", "Ready, Full-desktop mode" or "Ready, Apps-only mode".
    var state: String {
        guard isRunning else { return "Stopped" }
        guard ready else { return "Starting…" }
        return desktopShown ? "Ready, Full-desktop mode" : "Ready, Apps-only mode"
    }
    var id: String { instance.name }
    var isRunning: Bool { pid != nil }

    static func == (a: VMItem, b: VMItem) -> Bool {
        a.instance.name == b.instance.name && a.pid == b.pid && a.desktopShown == b.desktopShown
            && a.ready == b.ready
            && a.instance.settings.summary == b.instance.settings.summary
            && a.instance.settings.sharedFolders == b.instance.settings.sharedFolders
            && a.instance.settings.sharing == b.instance.settings.sharing
            && a.instance.settings.readOnlyFolders == b.instance.settings.readOnlyFolders
            && a.instance.settings.userFoldersReadOnly == b.instance.settings.userFoldersReadOnly
            && a.instance.settings.portForwards == b.instance.settings.portForwards
            && a.instance.settings.microphone == b.instance.settings.microphone
            && a.instance.settings.usbPassthrough == b.instance.settings.usbPassthrough
            && a.instance.settings.programsIdleMinutes == b.instance.settings.programsIdleMinutes
            && a.instance.settings.appsInApplications == b.instance.settings.appsInApplications
            && a.instance.settings.appsInOpenWith == b.instance.settings.appsInOpenWith
    }
}

extension InstanceSettings {
    var memoryGiB: Int {
        get { max(1, memoryMiB / 1024) }
        set { memoryMiB = newValue * 1024 }
    }

    var summary: String {
        "\(cpus) CPUs · \(memoryGiB) GB memory · \(diskGiB) GB disk"
            + (gpuAcceleration ? (vulkan ? " · GPU, Vulkan" : " · GPU") : "")
    }

    static let releases: [(codename: String, title: String)] = [
        ("noble", "Ubuntu 24.04 LTS"),
        ("resolute", "Ubuntu 26.04 LTS"),
    ]

    var releaseTitle: String {
        Self.releases.first { $0.codename == release }?.title ?? "Ubuntu (\(release))"
    }
}

enum Host {
    static var cpuCount: Int { ProcessInfo.processInfo.processorCount }
    static var memoryGiB: Int { Int(ProcessInfo.processInfo.physicalMemory >> 30) }
    static var supportsGPUAcceleration: Bool {
        if #available(macOS 27.0, *) { return true }
        return false
    }
}

@MainActor
final class ManagerModel: ObservableObject {
    @Published var items: [VMItem] = []
    @Published var selection: String?
    @Published var errorMessage: String?
    @Published var showingNewSheet = false {
        didSet { if showingNewSheet && !oldValue { resetDraft() } }
    }
    @Published var confirmingDelete = false
    /// The Linux programs of each virtual machine, and a line of status under them.
    @Published var programs: [String: [LinuxProgram]] = [:]
    @Published var programsMessage: [String: String] = [:]
    /// The machines whose program support is being set up right now.
    @Published var programsSetup: Set<String> = []
    private var programsDate: [String: Date] = [:]

    /// Installs the program support in a running machine, off the main thread.
    func setUpPrograms(_ name: String) {
        guard let item = items.first(where: { $0.id == name }), !programsSetup.contains(name) else { return }
        programsSetup.insert(name)
        programsMessage[name] = nil
        let instance = item.instance
        DispatchQueue.global().async {
            let problem = ProgramSetup.run(instance)
            DispatchQueue.main.async {
                self.programsSetup.remove(name)
                self.programsMessage[name] = problem.map { "App support could not be set up. \($0)" }
            }
        }
    }
    var lastOpened: (name: String, date: Date)?

    /// Reads a machine's list of programs again when its file has changed.
    func reloadPrograms(_ instance: Instance) {
        let date = ProgramStore.listDate(instance)
        guard programs[instance.name] == nil || date != programsDate[instance.name] else { return }
        programsDate[instance.name] = date
        programs[instance.name] = ProgramStore.load(instance)
    }
    // The new virtual machine being filled in. Kept here rather than in view state: the
    // SwiftUI state macros need the full Xcode toolchain, and this builds without it.
    @Published var draftName = ""
    @Published var draft = InstanceSettings()
    @Published var draftStartNow = true
    /// New sheet: build the base image of the release again before the machine is made.
    @Published var draftRebuildBase = false
    /// The password typed in the New sheet. Empty when the app is to generate one.
    @Published var draftPassword = ""
    @Published var draftPasswordRepeat = ""
    @Published var draftGeneratePassword = false
    // The forwarded port being filled in, for the selected virtual machine.
    @Published var forwardHostPort = ""
    @Published var forwardGuestPort = ""
    @Published var forwardAnyAddress = false
    /// What each running VM's process reports about its forwarded ports, by VM name.
    @Published var forwardStatus: [String: [PortForwardStatus]] = [:]
    private var timer: Timer?

    init(polling: Bool = true) {
        reload()
        selection = items.first?.id
        guard polling else { return }
        // Running state changes outside this process, so it is polled.
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshRunningState() }
        }
    }

    var selected: VMItem? { items.first { $0.id == selection } }

    func resetDraft() {
        var settings = InstanceSettings()
        settings.cpus = min(4, Host.cpuCount)
        settings.memoryMiB = min(8, max(2, Host.memoryGiB / 2)) * 1024
        settings.gpuAcceleration = Host.supportsGPUAcceleration
        draft = settings
        draftName = ""
        draftStartNow = true
        draftRebuildBase = false
        draftPassword = ""
        draftPasswordRepeat = ""
        draftGeneratePassword = false
    }

    /// Whether the process of a running virtual machine noted that Ubuntu answers. A
    /// process that has run for five minutes counts as ready: it may be of a version
    /// that leaves no note.
    static func isReady(_ instance: Instance) -> Bool {
        let files = FileManager.default
        if files.fileExists(atPath: instance.readyURL.path) { return true }
        let started = (try? files.attributesOfItem(atPath: InstanceStore.pidURL(instance.name).path))?[.modificationDate] as? Date
        return started.map { Date().timeIntervalSince($0) > 300 } ?? false
    }

    func reload() {
        items = InstanceStore.names().compactMap { name in
            guard let instance = try? Instance.load(name: name) else { return nil }
            let pid = InstanceStore.runningPID(name)
            return VMItem(
                instance: instance, pid: pid,
                desktopShown: pid != nil && FileManager.default.fileExists(atPath: instance.desktopShownURL.path),
                ready: pid != nil && ManagerModel.isReady(instance))
        }
        if selection == nil || !items.contains(where: { $0.id == selection }) {
            selection = items.first?.id
        }
        // Read here and not when a machine is first selected, so its programs are there at once.
        for item in items { reloadPrograms(item.instance) }
        refreshForwardStatus()
    }

    private func refreshRunningState() {
        let names = InstanceStore.names()
        if names != items.map(\.id) {
            reload()
            return
        }
        for index in items.indices {
            let pid = InstanceStore.runningPID(items[index].id)
            if items[index].pid != pid { items[index].pid = pid }
            let shown = pid != nil
                && FileManager.default.fileExists(atPath: items[index].instance.desktopShownURL.path)
            if items[index].desktopShown != shown { items[index].desktopShown = shown }
            let ready = pid != nil && ManagerModel.isReady(items[index].instance)
            if items[index].ready != ready { items[index].ready = ready }
            guard pid == nil, errorMessage == nil else { continue }
            // What the process of the virtual machine left when it ended on a fault.
            let instance = items[index].instance
            if let fault = try? String(contentsOf: instance.faultURL, encoding: .utf8) {
                try? FileManager.default.removeItem(at: instance.faultURL)
                _ = InstanceStore.takeStalePID(instance.name)
                errorMessage = fault + " Details are in \(instance.directory.path)/vm.log."
                log("Fault reported: \(fault)")
            } else if InstanceStore.takeStalePID(instance.name) {
                errorMessage = "The virtual machine “\(instance.name)” ended unexpectedly. Ubuntu was not shut down; "
                    + "its file system is checked at the next start. Details are in \(instance.directory.path)/vm.log."
                log("Fault reported: “\(instance.name)” ended unexpectedly")
            }
        }
        refreshForwardStatus()
    }

    private func refreshForwardStatus() {
        var status: [String: [PortForwardStatus]] = [:]
        for item in items where item.isRunning && !item.instance.settings.portForwards.isEmpty {
            if let data = try? Data(contentsOf: item.instance.portForwardStatusURL),
                let entries = try? JSONDecoder().decode([PortForwardStatus].self, from: data)
            {
                status[item.id] = entries
            }
        }
        if status != forwardStatus { forwardStatus = status }
    }

    /// Adds the port being filled in to the selected virtual machine.
    func addForward(to name: String) {
        guard let item = items.first(where: { $0.id == name }),
            let rule = forwardDraft(for: item.instance.settings)
        else { return }
        update(name) { $0.portForwards.append(rule) }
        forwardHostPort = ""
        forwardGuestPort = ""
        forwardAnyAddress = false
    }

    /// The rule the fields describe, or nil while they do not describe a usable one.
    /// An empty Mac port means the same number as in Ubuntu.
    func forwardDraft(for settings: InstanceSettings) -> PortForward? {
        func port(_ text: String) -> Int? {
            guard let number = Int(text.trimmingCharacters(in: .whitespaces)),
                (1...65535).contains(number)
            else { return nil }
            return number
        }
        guard let guest = port(forwardGuestPort) else { return nil }
        let hostText = forwardHostPort.trimmingCharacters(in: .whitespaces)
        guard let host = hostText.isEmpty ? guest : port(hostText),
            !settings.portForwards.contains(where: { $0.hostPort == host })
        else { return nil }
        return PortForward(hostPort: host, guestPort: guest, anyAddress: forwardAnyAddress)
    }

    func update(_ name: String, _ change: (inout InstanceSettings) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == name }) else { return }
        change(&items[index].instance.settings)
        attempt {
            try items[index].instance.save()
            if !items[index].isRunning { try InstanceStore.growDiskIfNeeded(items[index].instance) }
        }
    }

    /// `password` is the one the user chose; nil lets the app generate one on first start.
    func create(name: String, settings: InstanceSettings, start: Bool, password: String? = nil) -> Bool {
        do {
            var settings = settings
            settings.vulkan =
                settings.vulkan && settings.gpuAcceleration
                && InstanceSettings.vulkanReleases.contains(settings.release)
            let instance = try InstanceStore.create(name: name, settings: settings)
            if let password {
                // Only the hash is kept. The first start puts it in the cloud-init seed.
                let written = FileManager.default.createFile(
                    atPath: instance.passwordHashURL.path,
                    contents: Data((SHA512Crypt.hash(password) + "\n").utf8),
                    attributes: [.posixPermissions: 0o600])
                if !written { throw TopworkError("Could not save the password.") }
            }
            reload()
            selection = instance.name
            if start { self.start(instance.name) }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func start(_ name: String, programsOnly: Bool = false) {
        attempt {
            if let item = items.first(where: { $0.id == name }) {
                try InstanceStore.growDiskIfNeeded(item.instance)
            }
            try VMLauncher.start(name, programsOnly: programsOnly)
        }
    }

    func show(_ name: String) {
        guard let pid = InstanceStore.runningPID(name) else { return }
        // A machine started for its programs has no desktop window yet; this asks for it.
        if let item = items.first(where: { $0.id == name }) {
            try? LinuxApps.post("desktop", to: item.instance)
        }
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    /// Puts the desktop's window of a running machine away; it runs on for its programs.
    func hideDesktop(_ name: String) {
        guard let item = items.first(where: { $0.id == name }), item.isRunning else { return }
        try? LinuxApps.post("hidedesktop", to: item.instance)
    }

    func toggleDesktop(_ name: String) {
        guard let item = items.first(where: { $0.id == name }) else { return }
        if item.desktopShown { hideDesktop(name) } else { show(name) }
    }

    /// Asks the VM's process to shut the guest down. It stops by force after 30 seconds.
    func shutDown(_ name: String) {
        guard let pid = InstanceStore.runningPID(name) else { return }
        kill(pid, SIGTERM)
    }

    func delete(_ name: String) {
        let instance = items.first { $0.id == name }?.instance
        attempt {
            try InstanceStore.trash(name)
            // Its launchers in Applications would have nothing to open.
            if let instance { ProgramStore.removeFromApplications(instance) }
        }
        reload()
    }

    func copyPassword(_ name: String) {
        guard let item = items.first(where: { $0.id == name }),
            let password = try? String(contentsOf: item.instance.passwordURL, encoding: .utf8)
        else {
            errorMessage = "The password is created the first time the virtual machine starts."
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(
            password.trimmingCharacters(in: .whitespacesAndNewlines), forType: .string)
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch { errorMessage = error.localizedDescription }
    }
}

/// Starts a VM in its own process: the VM helper app inside this app's bundle.
enum VMLauncher {
    static let helperName = "TopworkVM.app"

    static var helperURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(helperName)")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func start(_ name: String, programsOnly: Bool = false) throws {
        guard InstanceStore.runningPID(name) == nil else { return }
        let arguments = programsOnly ? [name, "--programs"] : [name]
        if let helperURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.arguments = arguments
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: helperURL, configuration: configuration) {
                _, error in
                if let error { log("Could not start \(name): \(error.localizedDescription)") }
            }
        } else {
            // Not running from the assembled bundle (for example straight from `swift build`).
            let process = Process()
            process.executableURL = Bundle.main.executableURL
            process.arguments = arguments
            try process.run()
        }
    }
}

// MARK: Views

struct ManagerView: View {
    @ObservedObject var model: ManagerModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                ForEach(model.items) { item in
                    VMRow(item: item).tag(item.id)
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        model.showingNewSheet = true
                    } label: {
                        Label("New Virtual Machine", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    Text("Topwork \(AboutPanel.version)")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
        } detail: {
            if let item = model.selected {
                VMDetail(model: model, item: item)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "desktopcomputer").font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("No virtual machines yet").font(.title3)
                    Button("New Virtual Machine…") { model.showingNewSheet = true }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(isPresented: $model.showingNewSheet) { NewVMSheet(model: model) }
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

private struct VMRow: View {
    let item: VMItem

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(item.isRunning ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.instance.name).font(.body.weight(.medium))
                Text(item.isRunning && item.ready ? "Running" : item.state)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct VMDetail: View {
    @ObservedObject var model: ManagerModel
    let item: VMItem

    private var settings: InstanceSettings { item.instance.settings }
    private var name: String { item.instance.name }

    var body: some View {
        Form {
            Section {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(.title2.weight(.semibold))
                        HStack(spacing: 6) {
                            Text("\(settings.releaseTitle) · \(item.state)")
                                .foregroundStyle(.secondary)
                            if item.isRunning && !item.ready { ProgressView().controlSize(.small) }
                        }
                    }
                    Spacer()
                    if item.isRunning {
                        // The desktop in a window, or only the programs: switched while it runs.
                        Button(item.desktopShown ? "Switch to Apps-only Mode" : "Switch to Full-desktop Mode") { model.toggleDesktop(name) }
                            .help(item.desktopShown
                                ? "Closes the window of the Ubuntu desktop. Linux apps stay open as Mac windows."
                                : "Opens the Ubuntu desktop in a window. Linux apps stay open as Mac windows.")
                        Button("Shut Down") { model.shutDown(name) }
                    } else {
                        if settings.customGPUIsMainDisplay {
                            // The two modes of a virtual machine with Linux apps as Mac
                            // windows. Without them there is one way to start.
                            Button("Start in Apps-only Mode") { model.start(name, programsOnly: true) }
                                .help("Linux apps open as Mac windows. The Ubuntu desktop runs when Full-desktop mode is switched on.")
                            Button("Start in Full-desktop Mode") { model.start(name) }
                                .buttonStyle(.borderedProminent)
                                .help("The Ubuntu desktop opens in a window. Linux apps can also be opened as Mac windows.")
                        } else {
                            Button("Start") { model.start(name) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }

            // Linux programs in Mac windows need the frames on the Mac's GPU.
            if settings.customGPUIsAccelerated {
                ProgramsSection(model: model, item: item)
            }

            Section("Resources") {
                Stepper(
                    value: binding(\.cpus), in: 1...Host.cpuCount
                ) { LabeledContent("Processors", value: "\(settings.cpus)") }
                Stepper(
                    value: binding(\.memoryGiB), in: 2...max(2, Host.memoryGiB)
                ) { LabeledContent("Memory", value: "\(settings.memoryGiB) GB") }
                Stepper(
                    value: binding(\.diskGiB),
                    in: max(settings.diskGiB, InstanceStore.diskSizeGiB(item.instance) ?? 10)...2000,
                    step: 10
                ) { LabeledContent("Disk", value: "\(settings.diskGiB) GB") }
                .disabled(item.isRunning || settings.diskPath != nil)
                Text(
                    item.isRunning
                        ? "Changes apply the next time the virtual machine starts. The disk can only grow, and only while it is stopped."
                        : "The disk can only grow. Ubuntu extends its file system on the next start."
                )
                .font(.caption).foregroundStyle(.secondary)
            }

            SharingSection(
                settings: settings, defaultFolder: item.instance.defaultShareURL,
                note: "Changes apply the next time the virtual machine starts."
            ) { change in model.update(name) { change(&$0) } }

            Section("Port Forwarding") {
                ForEach(settings.portForwards, id: \.self) { rule in
                    HStack {
                        Image(systemName: "arrow.left.arrow.right")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                "Mac port \(String(rule.hostPort)) → Ubuntu port \(String(rule.guestPort))"
                            )
                            if rule.anyAddress {
                                Text("Open to other computers on the network")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let problem = forwardProblem(rule) {
                                Text(problem).font(.caption).foregroundStyle(.red)
                            }
                        }
                        Spacer()
                        Button {
                            model.update(name) { $0.portForwards.removeAll { $0 == rule } }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Stop forwarding this port")
                    }
                }
                HStack {
                    TextField("Ubuntu port", text: $model.forwardGuestPort, prompt: Text("3000"))
                        .frame(maxWidth: 170)
                    TextField("Mac port", text: $model.forwardHostPort, prompt: Text("same"))
                        .frame(maxWidth: 150)
                    Spacer()
                    Button("Add") { model.addForward(to: name) }
                        .disabled(model.forwardDraft(for: settings) == nil)
                }
                Toggle("Let other computers on the network connect", isOn: $model.forwardAnyAddress)
                Text(
                    "A program in Ubuntu that listens on the Ubuntu port is reachable on this Mac at localhost and the Mac port, for example http://localhost:3000. Changes apply at once."
                )
                .font(.caption).foregroundStyle(.secondary)
            }

            if USBSupport.isAvailableInThisBuild {
                Section("USB") {
                    Toggle("USB pass-through (experimental)", isOn: binding(\.usbPassthrough))
                    Text("Adds a USB menu to the virtual machine, used to hand a USB device of the Mac to Ubuntu. A connected device is assigned in the menu bar of the Mac, under Virtual Machine Accessories, with Use with Topwork VM. Tested with a USB drive. Webcams, audio devices and some game controllers are not supported by macOS. Changes apply the next time the virtual machine starts.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Sound") {
                Toggle("Let Ubuntu use the microphone", isOn: binding(\.microphone))
                Text("Ubuntu always plays sound through the Mac. With the microphone on, macOS asks once for permission when a virtual machine starts. Changes apply the next time the virtual machine starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Display") {
                LabeledContent(
                    "Graphics",
                    value: settings.gpuAcceleration
                        ? (settings.vulkan
                            ? "GPU accelerated (OpenGL, Vulkan)" : "GPU accelerated (OpenGL)")
                        : "Standard (software rendering)")
                LabeledContent("Resolution", value: settings.retina ? "Retina (2x)" : "Standard (1x)")
                Text("Chosen when the virtual machine was created.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Access") {
                LabeledContent("User name", value: "ubuntu")
                if item.instance.hasChosenPassword {
                    LabeledContent("Password", value: "The one you chose")
                } else {
                    LabeledContent("Password") {
                        Button("Copy to Clipboard") { model.copyPassword(name) }
                    }
                }
                LabeledContent("Files") {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([item.instance.directory])
                    }
                }
            }

            Section {
                Button("Delete Virtual Machine…", role: .destructive) { model.confirmingDelete = true }
                    .disabled(item.isRunning)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Delete “\(name)”?", isPresented: $model.confirmingDelete, titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) { model.delete(name) }
        } message: {
            Text("The virtual machine and its disk are moved to the Trash.")
        }
    }

    private func forwardProblem(_ rule: PortForward) -> String? {
        guard item.isRunning else { return nil }
        return model.forwardStatus[name]?.first { $0.hostPort == rule.hostPort }?.error
    }

    private func binding<T>(_ keyPath: WritableKeyPath<InstanceSettings, T>) -> Binding<T> {
        Binding(
            get: { item.instance.settings[keyPath: keyPath] },
            set: { value in model.update(name) { $0[keyPath: keyPath] = value } })
    }
}

enum FolderPicker {
    static func pick() -> [String] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share"
        panel.message = "Choose folders to share with the virtual machine"
        return panel.runModal() == .OK ? panel.urls.map(\.path) : []
    }
}

/// The part of a form that selects what of the Mac a virtual machine gets.
struct SharingSection: View {
    let settings: InstanceSettings
    /// The private folder of an existing virtual machine, shown while no folder is selected.
    let defaultFolder: URL?
    let note: String
    let update: (@escaping (inout InstanceSettings) -> Void) -> Void

    private var usesUserFolders: Bool { settings.sharing == InstanceSettings.sharingUserFolders }

    var body: some View {
        Section("Sharing with the Mac") {
            Picker(
                "Share",
                selection: Binding(
                    get: { settings.sharing },
                    set: { value in update { $0.sharing = value } })
            ) {
                Text("Nothing").tag(InstanceSettings.sharingNone)
                Text("Selected folders").tag(InstanceSettings.sharingFolders)
                Text("Mac user folders").tag(InstanceSettings.sharingUserFolders)
            }
            if usesUserFolders {
                Picker(
                    "Access to the Mac user folders",
                    selection: Binding(
                        get: { settings.userFoldersReadOnly },
                        set: { value in update { $0.userFoldersReadOnly = value } })
                ) {
                    Text("Read only").tag(true)
                    Text("Read and write").tag(false)
                }
            }
            if settings.sharing != InstanceSettings.sharingNone {
                if !usesUserFolders, settings.sharedFolders.isEmpty, let defaultFolder {
                    LabeledContent("Folder of this virtual machine") {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([defaultFolder])
                        }
                    }
                }
                ForEach(settings.sharedFolders, id: \.self) { folder in
                    HStack {
                        Image(systemName: "folder")
                        Text(folder).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Picker(
                            "Access",
                            selection: Binding(
                                get: { settings.readOnlyFolders.contains(folder) },
                                set: { readOnly in
                                    update {
                                        $0.readOnlyFolders.removeAll { $0 == folder }
                                        if readOnly { $0.readOnlyFolders.append(folder) }
                                    }
                                })
                        ) {
                            Text("Read and write").tag(false)
                            Text("Read only").tag(true)
                        }
                        .labelsHidden().fixedSize()
                        Button {
                            update {
                                $0.sharedFolders.removeAll { $0 == folder }
                                $0.readOnlyFolders.removeAll { $0 == folder }
                            }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Stop sharing this folder")
                    }
                    if SharingSection.exposesHome(folder) {
                        Label(
                            "This folder contains the home folder of the Mac user: keys, access tokens, application data in Library and the disks of the virtual machines. Every program in Ubuntu can read them"
                                + (settings.readOnlyFolders.contains(folder)
                                    ? "." : " and change or delete them."),
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption).foregroundStyle(.orange)
                    }
                }
                Button(usesUserFolders ? "Add Another Folder…" : "Add Folder…") {
                    for path in FolderPicker.pick() where !settings.sharedFolders.contains(path) {
                        update { $0.sharedFolders.append(path) }
                    }
                }
            }
            Text(explanation + " " + note).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var explanation: String {
        switch settings.sharing {
        case InstanceSettings.sharingNone:
            return "Ubuntu gets no folder of the Mac."
        case InstanceSettings.sharingUserFolders:
            return "Desktop, Documents, Downloads, Pictures, Music and Movies of the Mac appear in Ubuntu under /mnt/host, also reachable as “Host” in the home folder. macOS asks for permission for some of them when the virtual machine starts."
        default:
            if settings.sharedFolders.isEmpty {
                return "With no folder selected, the virtual machine gets an empty folder of its own. It appears in Ubuntu at /mnt/host, also reachable as “Host” in the home folder."
            }
            return settings.sharedFolders.count == 1
                ? "The folder appears in Ubuntu at /mnt/host, also reachable as “Host” in the home folder."
                : "Each folder appears in Ubuntu under /mnt/host, also reachable as “Host” in the home folder."
        }
    }

    /// Whether a folder is the home folder of the Mac user or contains it.
    static func exposesHome(_ folder: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        let path = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath().path
        return home == path || home.hasPrefix(path == "/" ? "/" : path + "/")
    }
}

struct NewVMSheet: View {
    @ObservedObject var model: ManagerModel
    private var name: String { model.draftName }
    private var settings: InstanceSettings { model.draft }
    private func dismiss() { model.showingNewSheet = false }

    private var vulkanAvailable: Bool {
        settings.gpuAcceleration && InstanceSettings.vulkanReleases.contains(settings.release)
    }
    /// Shows off whenever the choice does not apply, without forgetting what was chosen.
    private var vulkanChoice: Binding<Bool> {
        Binding(
            get: { model.draft.vulkan && vulkanAvailable },
            set: { model.draft.vulkan = $0 })
    }

    private var nameProblem: String? {
        if name.isEmpty { return nil }
        if !InstanceStore.isValidName(name) { return "Use lowercase letters, digits and dashes." }
        if InstanceStore.exists(name) { return "This name is already in use." }
        return nil
    }

    private var passwordProblem: String? {
        if model.draftPasswordRepeat.isEmpty || model.draftPassword == model.draftPasswordRepeat {
            return nil
        }
        return "The two passwords are different."
    }
    private var passwordReady: Bool {
        model.draftGeneratePassword
            || (!model.draftPassword.isEmpty && model.draftPassword == model.draftPasswordRepeat)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("New Virtual Machine") {
                    TextField("Name", text: $model.draftName, prompt: Text("for example: dev"))
                    if let nameProblem {
                        Text(nameProblem).font(.caption).foregroundStyle(.red)
                    }
                    Picker("System", selection: $model.draft.release) {
                        ForEach(InstanceSettings.releases, id: \.codename) {
                            Text($0.title).tag($0.codename)
                        }
                    }
                }
                Section("Password") {
                    Picker("Password for the user ubuntu", selection: $model.draftGeneratePassword) {
                        Text("Choose my own").tag(false)
                        Text("Generate one").tag(true)
                    }
                    if model.draftGeneratePassword {
                        Text("The app makes a password and keeps it on this Mac. Copy it from the virtual machine's settings.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        SecureField("Password", text: $model.draftPassword)
                        SecureField("Repeat password", text: $model.draftPasswordRepeat)
                        if let passwordProblem {
                            Text(passwordProblem).font(.caption).foregroundStyle(.red)
                        }
                        Text("Ubuntu asks for it when you log in or unlock the screen. The app does not keep it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Resources") {
                    Stepper(value: $model.draft.cpus, in: 1...Host.cpuCount) {
                        LabeledContent("Processors", value: "\(settings.cpus)")
                    }
                    Stepper(value: $model.draft.memoryGiB, in: 2...max(2, Host.memoryGiB)) {
                        LabeledContent("Memory", value: "\(settings.memoryGiB) GB")
                    }
                    Stepper(value: $model.draft.diskGiB, in: 20...2000, step: 10) {
                        LabeledContent("Disk", value: "\(settings.diskGiB) GB")
                    }
                }
                Section("Display") {
                    Toggle("GPU acceleration (OpenGL)", isOn: $model.draft.gpuAcceleration)
                        .disabled(!Host.supportsGPUAcceleration)
                    Toggle("Vulkan (experimental)", isOn: vulkanChoice)
                        .disabled(!vulkanAvailable)
                    Toggle("Retina resolution", isOn: $model.draft.retina)
                    Text(
                        (Host.supportsGPUAcceleration ? "" : "GPU acceleration needs macOS 27. ")
                            + "Vulkan needs GPU acceleration and Ubuntu 26.04, and installs a "
                            + "newer kernel from the proposed updates. "
                            + "These cannot be changed later."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
                Section("Sound") {
                    Toggle("Let Ubuntu use the microphone", isOn: $model.draft.microphone)
                    Text("Can be changed later.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                SharingSection(
                    settings: settings, defaultFolder: nil, note: "Can be changed later."
                ) { change in change(&model.draft) }
                Section {
                    Toggle("Start it now", isOn: $model.draftStartNow)
                    if let days = ImagePreparer.baseImageAgeInDays(release: settings.release),
                        days >= ImagePreparer.baseImageRefreshDays
                    {
                        Toggle("Build a new base image first", isOn: $model.draftRebuildBase)
                        Text("The base image of \(settings.releaseTitle) is \(days) days old, and a new virtual machine starts with the packages of that day. Building a new one takes 8 to 15 minutes.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("The first virtual machine of an Ubuntu release downloads Ubuntu and installs the desktop, which takes about a quarter of an hour. Later ones start in under a minute.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") {
                    let password = model.draftGeneratePassword ? nil : model.draftPassword
                    if model.draftRebuildBase { ImagePreparer.discardBaseImage(release: settings.release) }
                    if model.create(
                        name: name, settings: settings, start: model.draftStartNow, password: password)
                    {
                        model.draftPassword = ""
                        model.draftPasswordRepeat = ""
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || nameProblem != nil || !passwordReady)
            }
            .padding(16)
        }
        .frame(width: 480, height: 640)
    }
}

// MARK: Window

@MainActor
final class ManagerWindowController {
    let model = ManagerModel()
    let window: NSWindow

    init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Virtual Machines"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 700, height: 480)
        window.contentViewController = NSHostingController(rootView: ManagerView(model: model))
        window.setContentSize(NSSize(width: 860, height: 640))
        window.center()
        window.setFrameAutosaveName("ManagerWindow")
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
    }

    /// Renders a view to a PNG without showing it. A developer aid for checking the manager's
    /// layout when the screen cannot be seen.
    static func snapshot(_ what: String, to url: URL) -> Bool {
        let model = ManagerModel(polling: false)
        let size: NSSize
        let view: NSView
        switch what {
        case "new":
            size = NSSize(width: 480, height: 640)
            model.resetDraft()
            view = NSHostingView(rootView: NewVMSheet(model: model))
        default:
            if what != "manager" { model.selection = what }
            size = NSSize(width: 860, height: 700)
            view = NSHostingView(rootView: ManagerView(model: model))
        }
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.contentView = view
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return false
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }
}
