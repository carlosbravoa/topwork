import Foundation
import Virtualization

/// Boots a disk once, with no window, until its guest powers itself off. Used to install
/// the desktop into the base image that new virtual machines are copied from.
@MainActor
final class BaseImageBuilder: NSObject, VZVirtualMachineDelegate {
    /// Longer than any install seen (10 to 13 minutes), short enough to end a stuck one.
    static let timeout: TimeInterval = 45 * 60

    private var vm: VZVirtualMachine?
    private var continuation: CheckedContinuation<Void, Error>?

    /// Runs the guest on `disk` with the cloud-init seed `seed`. The guest's serial console
    /// is written to `console`. Returns when the guest has powered off.
    func run(disk: URL, seed: URL, console: URL, scratch: URL) async throws {
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = min(4, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        config.memorySize = min(
            4 << 30, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        config.platform = VZGenericPlatformConfiguration()
        let bootLoader = VZEFIBootLoader()
        bootLoader.variableStore = try VZEFIVariableStore(
            creatingVariableStoreAt: scratch.appendingPathComponent("efivars"))
        config.bootLoader = bootLoader
        config.storageDevices = [
            VZVirtioBlockDeviceConfiguration(
                attachment: try VZDiskImageStorageDeviceAttachment(
                    url: disk, readOnly: false, cachingMode: .cached, synchronizationMode: .fsync)),
            VZVirtioBlockDeviceConfiguration(
                attachment: try VZDiskImageStorageDeviceAttachment(url: seed, readOnly: true)),
        ]
        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [network]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        FileManager.default.createFile(atPath: console.path, contents: nil)
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: nil, fileHandleForWriting: try FileHandle(forWritingTo: console))
        config.serialPorts = [serial]
        try config.validate()

        let vm = VZVirtualMachine(configuration: config)
        vm.delegate = self
        self.vm = vm
        let deadline = Timer(timeInterval: Self.timeout, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finish(TopworkError("The desktop install did not finish in time.")) }
        }
        RunLoop.main.add(deadline, forMode: .common)
        defer { deadline.invalidate() }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            vm.start { result in
                if case .failure(let error) = result {
                    Task { @MainActor in self.finish(error) }
                }
            }
        }
    }

    private func finish(_ error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let vm, vm.canStop { vm.stop { _ in } }
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Task { @MainActor in self.finish(nil) }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        Task { @MainActor in self.finish(error) }
    }
}
