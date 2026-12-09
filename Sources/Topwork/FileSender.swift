import Foundation
import Virtualization

/// Sends files of the Mac to the guest's session agent, which puts them in the user's
/// Downloads folder (see guest/topwork-session-agent.py). Used for files dropped
/// on the VM window, and for `--send`.
final class FileSender {
    /// The vsock port the session agent listens on.
    static let guestPort: UInt32 = 5002

    private let instance: Instance
    private weak var socketDevice: VZVirtioSocketDevice?
    private var watcher: DispatchSourceFileSystemObject?

    init(instance: Instance, vm: VZVirtualMachine) {
        self.instance = instance
        socketDevice = vm.socketDevices.first as? VZVirtioSocketDevice
    }

    /// Sends files and folders. `completion` runs on the main queue with the number of items
    /// that arrived and the guest folder they are in, or with what went wrong.
    func send(_ urls: [URL], completion: @escaping (Result<(count: Int, folder: String), Error>) -> Void) {
        guard let socketDevice else {
            completion(.failure(TopworkError("The virtual machine has no channel to Ubuntu.")))
            return
        }
        socketDevice.connect(toPort: Self.guestPort) { result in
            switch result {
            case .failure:
                completion(.failure(TopworkError(
                    "Ubuntu is not ready to take files. Log in to Ubuntu first. "
                        + "A virtual machine made by an older version needs its guest agent updated.")))
            case .success(let connection):
                Thread.detachNewThread {
                    let outcome = Result { try Self.transfer(urls, over: connection.fileDescriptor) }
                    connection.close()
                    DispatchQueue.main.async { completion(outcome) }
                }
            }
        }
    }

    // MARK: `--send`

    /// The file through which `--send`, in another process, hands over paths: one per line.
    static func requestURL(_ instance: Instance) -> URL {
        instance.directory.appendingPathComponent("send-request")
    }

    /// Follows the instance directory for requests from `--send`.
    func watchRequests() {
        let descriptor = open(instance.directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.takeRequest() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watcher = source
        takeRequest()
    }

    private func takeRequest() {
        let url = Self.requestURL(instance)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        let urls = text.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
        guard !urls.isEmpty else { return }
        send(urls) { result in
            switch result {
            case .success(let done): log("Sent \(done.count) item(s) to \(done.folder) in Ubuntu")
            case .failure(let error): log("Sending files failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Transfer (on its own thread)

    private static func transfer(_ urls: [URL], over descriptor: Int32) throws -> (count: Int, folder: String) {
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0, flags & O_NONBLOCK != 0 { _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) }

        for url in urls {
            let name = url.lastPathComponent
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                throw TopworkError("“\(name)” is not there any more.")
            }
            if !isDirectory.boolValue {
                try put(url, as: name, over: descriptor)
                continue
            }
            // A folder goes file by file. Links are not followed, and empty folders are left out.
            let files = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [])
            let base = url.standardizedFileURL.path
            while let file = files?.nextObject() as? URL {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                else { continue }
                let relative = String(file.standardizedFileURL.path.dropFirst(base.count))
                try put(file, as: name + relative, over: descriptor)
            }
        }
        try write("done\n", to: descriptor)
        let words = try readLine(from: descriptor).split(separator: " ", maxSplits: 2).map(String.init)
        guard words.count == 3, words[0] == "ok", let count = Int(words[1]) else {
            throw TopworkError("Ubuntu did not confirm the files.")
        }
        return (count, words[2])
    }

    private static func put(_ url: URL, as path: String, over descriptor: Int32) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "%")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        try write("put \(size) \(encoded)\n", to: descriptor)
        var left = size
        while left > 0 {
            guard let data = try handle.read(upToCount: Int(min(left, 1 << 20))), !data.isEmpty else {
                throw TopworkError("“\(url.lastPathComponent)” changed while it was sent.")
            }
            try write(data, to: descriptor)
            left -= UInt64(data.count)
        }
        let reply = try readLine(from: descriptor)
        guard reply == "ok" else {
            throw TopworkError("Ubuntu could not save “\(url.lastPathComponent)”: \(reply)")
        }
    }

    private static func write(_ text: String, to descriptor: Int32) throws {
        try write(Data(text.utf8), to: descriptor)
    }

    private static func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if written <= 0 { throw TopworkError("The connection to Ubuntu broke.") }
                offset += written
            }
        }
    }

    private static func readLine(from descriptor: Int32) throws -> String {
        var line = [UInt8]()
        var byte: UInt8 = 0
        while line.count < 8192 {
            let count = read(descriptor, &byte, 1)
            if count != 1 { throw TopworkError("The connection to Ubuntu broke.") }
            if byte == UInt8(ascii: "\n") { break }
            line.append(byte)
        }
        return String(decoding: line, as: UTF8.self)
    }
}
