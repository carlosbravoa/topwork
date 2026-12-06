import Foundation
import Virtualization

/// Host end of the channel to the guest agent, over virtio-vsock.
///
/// The host listens and the guest connects, so the agent can come and go (boot, restart)
/// without the host having to poll. The protocol is one command or reply per line of text.
/// For now the only exchange is `ping` and `pong`.
///
/// Everything here runs on the main queue, which is also the VM's queue.
final class GuestChannel: NSObject, VZVirtioSocketListenerDelegate {
    /// The vsock port the guest agent connects to (see guest/multipass-desktop-agent.py).
    static let port: UInt32 = 5000

    private let listener = VZVirtioSocketListener()
    private var connection: VZVirtioSocketConnection?
    private var readSource: DispatchSourceRead?
    private var buffer = Data()
    private var pingSentAt: Date?

    var isConnected: Bool { connection != nil }

    /// Starts listening on the VM's socket device. Returns false if the VM has none.
    @discardableResult
    func attach(to vm: VZVirtualMachine) -> Bool {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
            log("Guest channel: the VM has no virtio socket device")
            return false
        }
        listener.delegate = self
        device.setSocketListener(listener, forPort: Self.port)
        log("Guest channel: listening on vsock port \(Self.port)")
        return true
    }

    func ping() {
        guard isConnected else {
            log("Guest channel: no agent connected, ping not sent")
            return
        }
        pingSentAt = Date()
        send("ping")
    }

    // MARK: VZVirtioSocketListenerDelegate

    func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        close()
        self.connection = connection
        log("Guest channel: agent connected from guest port \(connection.sourcePort)")

        let source = DispatchSource.makeReadSource(
            fileDescriptor: connection.fileDescriptor, queue: .main)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.resume()
        readSource = source

        ping()
        return true
    }

    // MARK: I/O

    private func send(_ line: String) {
        guard let connection else { return }
        log("Guest channel: sent \(line)")
        let bytes = Array((line + "\n").utf8)
        let written = bytes.withUnsafeBytes {
            write(connection.fileDescriptor, $0.baseAddress, $0.count)
        }
        if written != bytes.count {
            log("Guest channel: write failed (\(String(cString: strerror(errno))))")
            close()
        }
    }

    private func readAvailable() {
        guard let connection else { return }
        var chunk = [UInt8](repeating: 0, count: 4096)
        let count = read(connection.fileDescriptor, &chunk, chunk.count)
        guard count > 0 else {
            log("Guest channel: agent disconnected")
            close()
            return
        }
        buffer.append(contentsOf: chunk[0..<count])
        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...newline)
            handle(line.trimmingCharacters(in: .whitespaces))
        }
    }

    private func handle(_ line: String) {
        switch line {
        case "pong":
            let elapsed = pingSentAt.map { String(format: " (%.1f ms)", Date().timeIntervalSince($0) * 1000) }
            log("Guest channel: received pong\(elapsed ?? "")")
            pingSentAt = nil
        default:
            log("Guest channel: received unknown line \"\(line)\"")
        }
    }

    private func close() {
        readSource?.cancel()
        readSource = nil
        connection?.close()
        connection = nil
        buffer.removeAll()
    }
}
