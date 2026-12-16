import Foundation
import Virtualization

func log(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write("[\(stamp)] \(message)\n".data(using: .utf8)!)
}

struct TopworkError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A port of the guest made reachable on the Mac (see `PortForwarder`).
struct PortForward: Codable, Hashable {
    /// The port on the Mac.
    var hostPort: Int
    /// The port in Ubuntu.
    var guestPort: Int
    /// false: only programs on this Mac can connect. true: other computers on the Mac's
    /// networks can too.
    var anyAddress = false

    init(hostPort: Int, guestPort: Int, anyAddress: Bool = false) {
        self.hostPort = hostPort
        self.guestPort = guestPort
        self.anyAddress = anyAddress
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostPort = try c.decode(Int.self, forKey: .hostPort)
        guestPort = try c.decodeIfPresent(Int.self, forKey: .guestPort) ?? hostPort
        anyAddress = try c.decodeIfPresent(Bool.self, forKey: .anyAddress) ?? false
    }
}

/// The small JSON file that describes an instance. Every key is optional in the file.
struct InstanceSettings: Codable {
    var cpus = 4
    var memoryMiB = 8192
    var diskGiB = 40
    /// Ubuntu release codename used when the disk is first created.
    var release = "noble"
    /// Raw disk image. Defaults to `disk.raw` in the instance directory.
    var diskPath: String?
    /// cloud-init ISO. Defaults to `seed.iso` in the instance directory, built on first run.
    /// Set this, with `diskPath`, to boot a disk that was provisioned elsewhere.
    var seedPath: String?
    /// Host folders exposed to the guest under the `hostshare` virtiofs tag.
    /// Defaults to `share/` in the instance directory.
    var sharedFolders: [String] = []
    /// What of the Mac the guest sees: `none`, `folders` (the folders of `sharedFolders`) or
    /// `userFolders` (Desktop, Documents, Downloads, Pictures, Music and Movies of the Mac
    /// user, followed by the folders of `sharedFolders`).
    var sharing = InstanceSettings.sharingFolders
    /// The folders of `sharedFolders` that the guest can read and cannot change.
    var readOnlyFolders: [String] = []
    /// With `userFolders`: whether the guest can only read the Mac user folders.
    var userFoldersReadOnly = true
    static let sharingNone = "none"
    static let sharingFolders = "folders"
    static let sharingUserFolders = "userFolders"
    /// Ports of the guest that the Mac forwards to it. Followed while the VM runs.
    var portForwards: [PortForward] = []
    /// Kept stable so the guest keeps its DHCP lease. Generated on first run.
    var macAddress: String?
    /// true: the guest display has one pixel per screen pixel, and the guest scales its UI to 200%.
    /// false: one guest pixel per point, stretched by the host. Softer, but a quarter of the
    /// pixels to render and no help needed from the guest.
    var retina = true
    /// Lets the guest record from the Mac's microphone. On unless the user turns it off, so
    /// that a program in Ubuntu that records just works. The app asks macOS for the
    /// permission when the VM starts; left to itself, macOS would ask the first time Ubuntu
    /// opens the device, which can be at any moment, even while it shuts down.
    var microphone = true
    /// Experimental: a USB controller, and a USB menu to hand devices of the Mac to Ubuntu.
    /// Needs macOS 27 and a build with the USB entitlement.
    var usbPassthrough = false
    /// Minutes after the last Linux program's window closed until a machine that was
    /// started for its programs shuts down. 0: it keeps running.
    var programsIdleMinutes = 0
    /// Keeps a launcher of every Linux app in `~/Applications/Topwork`, where Spotlight and
    /// the Apps list of the Mac find them.
    var appsInApplications = false
    /// Offers the Linux apps under Open With of the Finder, also while the machine is stopped.
    var appsInOpenWith = false
    /// OpenGL acceleration for the guest, through the app's own GPU device and virglrenderer.
    /// Needs macOS 27. Chosen when the instance is created: the guest is then set up to use
    /// that device as its display (kernel parameter `video=Virtual-1:d`).
    var gpuAcceleration = false
    /// Developer switches for the GPU device. `gpuAcceleration` implies all three.
    /// `customGPU` alone adds the device in 2D mode and shows it in a second window.
    var customGPU = false
    /// With `customGPU`: shows the app's device in the main window instead of the framework's
    /// display. The framework's display stays attached, because input depends on it.
    var customGPUOnly = false
    /// With `customGPU`: offers OpenGL acceleration (virgl) to the guest.
    var customGPU3D = false
    /// Experimental: Vulkan for the guest (Venus on MoltenVK), on top of `gpuAcceleration`.
    /// Chosen when the instance is created: the guest then gets a kernel that knows about
    /// the Mac's 16 KB pages (7.2 or later; for Ubuntu 26.04, 7.3 from resolute-proposed).
    var vulkan = false
    /// Developer switch: offers the Vulkan features on the GPU device of an instance that was
    /// created without `vulkan`. The guest kernel is then yours to take care of.
    var customGPUVulkan = false
    /// Releases whose Mesa can place Vulkan memory on 16 KB boundaries.
    static let vulkanReleases: Set<String> = ["resolute"]
    var offersVulkan: Bool { customGPUIsAccelerated && (vulkan || customGPUVulkan) }

    var usesCustomGPU: Bool { gpuAcceleration || customGPU }
    var customGPUIsMainDisplay: Bool { gpuAcceleration || (customGPU && customGPUOnly) }
    var customGPUIsAccelerated: Bool { gpuAcceleration || (customGPU && customGPU3D) }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cpus = try c.decodeIfPresent(Int.self, forKey: .cpus) ?? cpus
        memoryMiB = try c.decodeIfPresent(Int.self, forKey: .memoryMiB) ?? memoryMiB
        diskGiB = try c.decodeIfPresent(Int.self, forKey: .diskGiB) ?? diskGiB
        release = try c.decodeIfPresent(String.self, forKey: .release) ?? release
        diskPath = try c.decodeIfPresent(String.self, forKey: .diskPath)
        seedPath = try c.decodeIfPresent(String.self, forKey: .seedPath)
        sharedFolders = try c.decodeIfPresent([String].self, forKey: .sharedFolders) ?? []
        sharing = try c.decodeIfPresent(String.self, forKey: .sharing) ?? sharing
        readOnlyFolders = try c.decodeIfPresent([String].self, forKey: .readOnlyFolders) ?? []
        userFoldersReadOnly =
            try c.decodeIfPresent(Bool.self, forKey: .userFoldersReadOnly) ?? userFoldersReadOnly
        portForwards = try c.decodeIfPresent([PortForward].self, forKey: .portForwards) ?? []
        macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress)
        retina = try c.decodeIfPresent(Bool.self, forKey: .retina) ?? retina
        microphone = try c.decodeIfPresent(Bool.self, forKey: .microphone) ?? microphone
        usbPassthrough = try c.decodeIfPresent(Bool.self, forKey: .usbPassthrough) ?? usbPassthrough
        programsIdleMinutes =
            try c.decodeIfPresent(Int.self, forKey: .programsIdleMinutes) ?? programsIdleMinutes
        appsInApplications =
            try c.decodeIfPresent(Bool.self, forKey: .appsInApplications) ?? appsInApplications
        appsInOpenWith = try c.decodeIfPresent(Bool.self, forKey: .appsInOpenWith) ?? appsInOpenWith
        gpuAcceleration =
            try c.decodeIfPresent(Bool.self, forKey: .gpuAcceleration) ?? gpuAcceleration
        customGPU = try c.decodeIfPresent(Bool.self, forKey: .customGPU) ?? customGPU
        customGPUOnly = try c.decodeIfPresent(Bool.self, forKey: .customGPUOnly) ?? customGPUOnly
        customGPU3D = try c.decodeIfPresent(Bool.self, forKey: .customGPU3D) ?? customGPU3D
        vulkan = try c.decodeIfPresent(Bool.self, forKey: .vulkan) ?? vulkan
        customGPUVulkan =
            try c.decodeIfPresent(Bool.self, forKey: .customGPUVulkan) ?? customGPUVulkan
    }
}

/// Where an instance keeps its state.
struct Instance {
    let name: String
    let directory: URL
    var settings: InstanceSettings

    var configURL: URL { directory.appendingPathComponent("config.json") }
    var efiVariableStoreURL: URL { directory.appendingPathComponent("efivars") }
    var seedISOURL: URL {
        if let path = settings.seedPath { return resolve(path) }
        return directory.appendingPathComponent("seed.iso")
    }

    /// Paths in the config file may start with `~` or be relative to the instance directory.
    private func resolve(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded) : directory.appendingPathComponent(expanded)
    }
    var machineIdentifierURL: URL { directory.appendingPathComponent("machine-id") }
    var passwordURL: URL { directory.appendingPathComponent("guest-password") }
    /// There while the running machine shows its desktop's window; the manager reads it.
    var desktopShownURL: URL { directory.appendingPathComponent("desktop-shown") }
    /// Written by the process of the virtual machine when Ubuntu answers: the list of
    /// programs with GPU acceleration, the guest agent without. The manager shows
    /// "Starting…" until then.
    var readyURL: URL { directory.appendingPathComponent("ready") }
    /// Written by the process of the virtual machine when it stops on a fault; the manager
    /// shows the text and removes the file.
    var faultURL: URL { directory.appendingPathComponent("fault") }
    /// Present when the user chose the password: its SHA-512 crypt hash, and no `guest-password`.
    var passwordHashURL: URL { directory.appendingPathComponent("guest-password-hash") }
    var hasChosenPassword: Bool { FileManager.default.fileExists(atPath: passwordHashURL.path) }
    /// Written by the VM's process while it runs: which forwarded ports are open.
    var portForwardStatusURL: URL { directory.appendingPathComponent("port-forwards.json") }

    var diskURL: URL {
        if let path = settings.diskPath { return resolve(path) }
        return directory.appendingPathComponent("disk.raw")
    }

    /// A folder of the Mac as the guest gets it.
    struct Share {
        /// Name under /mnt/host when the guest gets several folders.
        let name: String
        let url: URL
        let readOnly: Bool
    }

    /// The folders of the Mac user that `userFolders` shares.
    static var userFolderURLs: [URL] {
        let kinds: [FileManager.SearchPathDirectory] = [
            .desktopDirectory, .documentDirectory, .downloadsDirectory, .picturesDirectory,
            .musicDirectory, .moviesDirectory,
        ]
        return kinds.compactMap { FileManager.default.urls(for: $0, in: .userDomainMask).first }
    }

    /// The private folder of the virtual machine, shared when no folder is selected.
    var defaultShareURL: URL { directory.appendingPathComponent("share", isDirectory: true) }

    /// The folders the guest gets, in the order of their names under /mnt/host.
    var shares: [Share] {
        var result: [Share] = []
        func add(_ url: URL, readOnly: Bool) {
            var name = url.lastPathComponent
            var suffix = 2
            while result.contains(where: { $0.name == name }) {
                name = "\(url.lastPathComponent)-\(suffix)"
                suffix += 1
            }
            result.append(Share(name: name, url: url, readOnly: readOnly))
        }
        switch settings.sharing {
        case InstanceSettings.sharingNone:
            return []
        case InstanceSettings.sharingUserFolders:
            for url in Instance.userFolderURLs {
                add(url, readOnly: settings.userFoldersReadOnly)
            }
        default:
            if settings.sharedFolders.isEmpty { add(defaultShareURL, readOnly: false) }
        }
        for folder in settings.sharedFolders {
            add(
                URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true),
                readOnly: settings.readOnlyFolders.contains(folder))
        }
        return result
    }

    /// Whether the only folder is mounted at /mnt/host itself. The Mac user folders always
    /// appear under their names.
    var shareIsRoot: Bool {
        settings.sharing != InstanceSettings.sharingUserFolders && shares.count == 1
    }

    static let supportDirectory: URL = {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Topwork", isDirectory: true)
    }()

    /// Loads the instance, creating its directory and config file on first use.
    static func load(name: String) throws -> Instance {
        let fm = FileManager.default
        let directory = supportDirectory.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var instance = Instance(name: name, directory: directory, settings: InstanceSettings())
        if fm.fileExists(atPath: instance.configURL.path) {
            let data = try Data(contentsOf: instance.configURL)
            do {
                instance.settings = try JSONDecoder().decode(InstanceSettings.self, from: data)
            } catch {
                throw TopworkError("Cannot read \(instance.configURL.path): \(error.localizedDescription)")
            }
        }

        if instance.settings.macAddress == nil {
            instance.settings.macAddress = VZMACAddress.randomLocallyAdministered().string
            try instance.save()
        }
        // The Mac user folders exist, and macOS asks for permission on access to them.
        if instance.settings.sharing != InstanceSettings.sharingUserFolders {
            for share in instance.shares {
                try fm.createDirectory(at: share.url, withIntermediateDirectories: true)
            }
        }
        return instance
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(settings).write(to: configURL, options: .atomic)
    }
}

/// The instances on disk, and which of them are running.
///
/// Each running VM is its own process (the VM helper app). It records its process ID in
/// `vm.pid` in the instance directory, which is how the manager finds it.
enum InstanceStore {
    static func names() -> [String] {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(atPath: Instance.supportDirectory.path)) ?? []
        return entries.filter {
            fm.fileExists(
                atPath: Instance.supportDirectory.appendingPathComponent("\($0)/config.json").path)
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Lowercase letters, digits and dashes: the name is also the guest's host name.
    static func isValidName(_ name: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        return !name.isEmpty && name.count <= 40 && name.allSatisfy(allowed.contains)
            && !name.hasPrefix("-") && !name.hasSuffix("-")
    }

    static func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(
            atPath: Instance.supportDirectory.appendingPathComponent(name).path)
    }

    static func create(name: String, settings: InstanceSettings) throws -> Instance {
        guard isValidName(name) else {
            throw TopworkError("Use lowercase letters, digits and dashes for the name.")
        }
        guard !exists(name) else { throw TopworkError("A virtual machine named \(name) already exists.") }
        var instance = Instance(
            name: name, directory: Instance.supportDirectory.appendingPathComponent(name),
            settings: settings)
        try FileManager.default.createDirectory(
            at: instance.directory, withIntermediateDirectories: true)
        instance.settings.macAddress = VZMACAddress.randomLocallyAdministered().string
        try instance.save()
        return instance
    }

    /// Left by the process of a virtual machine that ended without removing its `vm.pid`
    /// (a crash). Answers true once and removes the file.
    static func takeStalePID(_ name: String) -> Bool {
        let url = pidURL(name)
        guard FileManager.default.fileExists(atPath: url.path), runningPID(name) == nil else { return false }
        try? FileManager.default.removeItem(at: url)
        return true
    }

    static func pidURL(_ name: String) -> URL {
        Instance.supportDirectory.appendingPathComponent("\(name)/vm.pid")
    }

    /// The process that runs the instance, if it is alive.
    static func runningPID(_ name: String) -> pid_t? {
        guard let text = try? String(contentsOf: pidURL(name), encoding: .utf8),
            let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0,
            kill(pid, 0) == 0
        else { return nil }
        return pid
    }

    /// Moves the instance to the Trash, disk included.
    static func trash(_ name: String) throws {
        guard runningPID(name) == nil else {
            throw TopworkError("Shut the virtual machine down before deleting it.")
        }
        try FileManager.default.trashItem(
            at: Instance.supportDirectory.appendingPathComponent(name), resultingItemURL: nil)
    }

    /// Grows the raw disk to the size in the settings. The guest extends its root partition
    /// on the next boot. Shrinking is not supported.
    static func growDiskIfNeeded(_ instance: Instance) throws {
        guard instance.settings.diskPath == nil,
            FileManager.default.fileExists(atPath: instance.diskURL.path)
        else { return }
        let wanted = UInt64(instance.settings.diskGiB) << 30
        let handle = try FileHandle(forWritingTo: instance.diskURL)
        defer { try? handle.close() }
        if try handle.seekToEnd() < wanted { try handle.truncate(atOffset: wanted) }
    }

    static func diskSizeGiB(_ instance: Instance) -> Int? {
        guard
            let size = try? FileManager.default.attributesOfItem(atPath: instance.diskURL.path)[
                .size] as? UInt64
        else { return nil }
        return Int(size >> 30)
    }
}
