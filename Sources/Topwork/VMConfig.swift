import Foundation
import Virtualization

/// Builds the `VZVirtualMachineConfiguration` for an instance.
///
/// Disk, seed ISO, EFI, entropy and balloon follow the Multipass `applevz` backend
/// (`src/platform/backends/applevz/applevz_bridge.mm`). Everything else is what that backend lacks.
enum VMConfig {
    static let shareTag = "hostshare"
    static let initialDisplaySize = (width: 1920, height: 1200)

    static func build(
        for instance: Instance, customDevices: [NSObject] = []
    ) throws -> VZVirtualMachineConfiguration {
        let settings = instance.settings
        let config = VZVirtualMachineConfiguration()

        config.cpuCount = clamp(
            settings.cpus,
            VZVirtualMachineConfiguration.minimumAllowedCPUCount,
            VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        config.memorySize = clamp(
            UInt64(settings.memoryMiB) * 1024 * 1024,
            VZVirtualMachineConfiguration.minimumAllowedMemorySize,
            VZVirtualMachineConfiguration.maximumAllowedMemorySize)

        // Platform and boot
        let platform = VZGenericPlatformConfiguration()
        platform.machineIdentifier = try machineIdentifier(at: instance.machineIdentifierURL)
        config.platform = platform

        let bootLoader = VZEFIBootLoader()
        bootLoader.variableStore = try efiVariableStore(at: instance.efiVariableStoreURL)
        config.bootLoader = bootLoader

        // Storage. Cached mode avoids the disk corruption seen on ARM hosts (same as Multipass).
        let disk = try VZDiskImageStorageDeviceAttachment(
            url: instance.diskURL,
            readOnly: false,
            cachingMode: .cached,
            synchronizationMode: .fsync)
        let seed = try VZDiskImageStorageDeviceAttachment(url: instance.seedISOURL, readOnly: true)
        config.storageDevices = [
            VZVirtioBlockDeviceConfiguration(attachment: disk),
            VZVirtioBlockDeviceConfiguration(attachment: seed),
        ]

        // Display
        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [
            VZVirtioGraphicsScanoutConfiguration(
                widthInPixels: initialDisplaySize.width,
                heightInPixels: initialDisplaySize.height)
        ]
        // Kept even when the app's own GPU is the display: without a framework display,
        // VZVirtualMachineView forwards no keyboard or pointer events (see NOTES.md).
        config.graphicsDevices = [graphics]

        // Input
        config.keyboards = [VZUSBKeyboardConfiguration()]
        config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]

        // A USB controller for devices of the Mac that are attached while the machine runs.
        if #available(macOS 27.0, *), settings.usbPassthrough, USBPassthrough.isEntitled {
            config.usbControllers = [VZXHCIControllerConfiguration()]
        }

        // Audio
        let sound = VZVirtioSoundDeviceConfiguration()
        let output = VZVirtioSoundDeviceOutputStreamConfiguration()
        output.sink = VZHostAudioOutputStreamSink()
        sound.streams = [output]
        // Only on request: the input stream is what makes macOS ask for the microphone.
        if settings.microphone {
            let input = VZVirtioSoundDeviceInputStreamConfiguration()
            input.source = VZHostAudioInputStreamSource()
            sound.streams.append(input)
        }
        config.audioDevices = [sound]

        // Clipboard, through the SPICE agent port
        let console = VZVirtioConsoleDeviceConfiguration()
        let spicePort = VZVirtioConsolePortConfiguration()
        spicePort.name = VZSpiceAgentPortAttachment.spiceAgentPortName
        let spice = VZSpiceAgentPortAttachment()
        spice.sharesClipboard = true
        spicePort.attachment = spice
        console.ports[0] = spicePort
        config.consoleDevices = [console]

        // Network. NAT needs no root and no extra entitlement.
        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        if let mac = settings.macAddress.flatMap(VZMACAddress.init(string:)) {
            network.macAddress = mac
        }
        config.networkDevices = [network]

        // Shared folders
        let folders = instance.sharedFolderURLs
        let fileSystem = VZVirtioFileSystemDeviceConfiguration(tag: shareTag)
        if folders.count == 1 {
            fileSystem.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: folders[0], readOnly: false))
        } else {
            var directories: [String: VZSharedDirectory] = [:]
            for folder in folders {
                directories[uniqueName(folder.lastPathComponent, in: directories)] =
                    VZSharedDirectory(url: folder, readOnly: false)
            }
            fileSystem.share = VZMultipleDirectoryShare(directories: directories)
        }
        config.directorySharingDevices = [fileSystem]

        // Guest channel
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        // Misc
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        // Prototype devices implemented by the app
        if #available(macOS 27.0, *) {
            config.customVirtioDevices = customDevices.compactMap {
                $0 as? VZCustomVirtioDeviceConfiguration
            }
        }

        try config.validate()
        return config
    }

    /// Multipass recreates the variable store on every start. We keep it, so boot entries persist.
    private static func efiVariableStore(at url: URL) throws -> VZEFIVariableStore {
        if FileManager.default.fileExists(atPath: url.path) {
            return VZEFIVariableStore(url: url)
        }
        return try VZEFIVariableStore(creatingVariableStoreAt: url)
    }

    private static func machineIdentifier(at url: URL) throws -> VZGenericMachineIdentifier {
        if let data = try? Data(contentsOf: url),
            let identifier = VZGenericMachineIdentifier(dataRepresentation: data)
        {
            return identifier
        }
        let identifier = VZGenericMachineIdentifier()
        try identifier.dataRepresentation.write(to: url, options: .atomic)
        return identifier
    }

    /// Where a file of the Mac is in the guest, if it is inside one of the shared folders
    /// (mounted at /mnt/host; with several folders, each under its name).
    static func guestPath(for file: URL, instance: Instance) -> String? {
        let path = file.resolvingSymlinksInPath().path
        let folders = instance.sharedFolderURLs
        var names: [String: VZSharedDirectory] = [:]
        for folder in folders {
            var mount = "/mnt/host"
            if folders.count > 1 {
                let name = uniqueName(folder.lastPathComponent, in: names)
                names[name] = VZSharedDirectory(url: folder, readOnly: false)
                mount += "/" + name
            }
            let root = folder.resolvingSymlinksInPath().path
            if path == root { return mount }
            if path.hasPrefix(root + "/") { return mount + String(path.dropFirst(root.count)) }
        }
        return nil
    }

    private static func uniqueName(_ name: String, in used: [String: VZSharedDirectory]) -> String {
        var candidate = name
        var suffix = 2
        while used[candidate] != nil {
            candidate = "\(name)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    private static func clamp<T: Comparable>(_ value: T, _ low: T, _ high: T) -> T {
        min(max(value, low), high)
    }
}
