import Foundation
import Virtualization

func log(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write("[\(stamp)] \(message)\n".data(using: .utf8)!)
}

struct PoCError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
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
    /// Kept stable so the guest keeps its DHCP lease. Generated on first run.
    var macAddress: String?
    /// true: the guest display has one pixel per screen pixel, and the guest scales its UI to 200%.
    /// false: one guest pixel per point, stretched by the host. Softer, but a quarter of the
    /// pixels to render and no help needed from the guest.
    var retina = true
    /// Prototype: adds a second, app-implemented virtio-gpu device and shows it in its own
    /// window. Needs macOS 27.
    var customGPU = false
    /// Prototype: with `customGPU`, shows the app's device in the main window instead of the
    /// framework's display. The framework's display stays attached, because input depends on
    /// it; the guest has to ignore it (kernel parameter `video=Virtual-1:d`).
    var customGPUOnly = false
    /// Prototype: with `customGPU`, offers OpenGL acceleration (virgl) to the guest.
    var customGPU3D = false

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
        macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress)
        retina = try c.decodeIfPresent(Bool.self, forKey: .retina) ?? retina
        customGPU = try c.decodeIfPresent(Bool.self, forKey: .customGPU) ?? customGPU
        customGPUOnly = try c.decodeIfPresent(Bool.self, forKey: .customGPUOnly) ?? customGPUOnly
        customGPU3D = try c.decodeIfPresent(Bool.self, forKey: .customGPU3D) ?? customGPU3D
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

    var diskURL: URL {
        if let path = settings.diskPath { return resolve(path) }
        return directory.appendingPathComponent("disk.raw")
    }

    var sharedFolderURLs: [URL] {
        if settings.sharedFolders.isEmpty {
            return [directory.appendingPathComponent("share", isDirectory: true)]
        }
        return settings.sharedFolders.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        }
    }

    static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MultipassDesktopPoC", isDirectory: true)
    }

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
                throw PoCError("Cannot read \(instance.configURL.path): \(error.localizedDescription)")
            }
        }

        if instance.settings.macAddress == nil {
            instance.settings.macAddress = VZMACAddress.randomLocallyAdministered().string
            try instance.save()
        }
        for folder in instance.sharedFolderURLs {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return instance
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(settings).write(to: configURL, options: .atomic)
    }
}
