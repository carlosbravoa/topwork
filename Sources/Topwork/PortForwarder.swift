import Foundation
import Virtualization

/// Makes ports of the guest reachable on the Mac: `localhost:8080` on the Mac ends up at
/// port 8080 in Ubuntu, for someone working on a web app in the guest.
///
/// The VM's process listens on the Mac's port. Each connection is carried into the guest
/// over virtio-vsock to the guest agent, which connects to the port on the guest's own
/// loopback address. That reaches servers that only listen on `localhost`, which is what
/// development servers do by default, and it does not depend on the guest's network.
/// A guest whose agent predates this (or is not running) is reached at its address on the
/// Mac's NAT network instead, where only servers listening on all addresses answer.
///
/// `apply` runs on the main queue, which is also the VM's queue. Accepting and copying run
/// on their own queue and threads.
final class PortForwarder {
    /// The vsock port the guest agent listens on (see guest/topwork-agent.py).
    static let guestPort: UInt32 = 5001

    private struct Listener {
        var rule: PortForward
        var sources: [DispatchSourceRead]
    }

    private let instance: Instance
    private let socketDevice: VZVirtioSocketDevice?
    private let queue = DispatchQueue(label: "port-forwarder")
    private var listeners: [Listener] = []
    private var status: [PortForwardStatus] = []
    private var watcher: DispatchSourceFileSystemObject?
    private var applied: [PortForward]?

    init(instance: Instance, vm: VZVirtualMachine) {
        self.instance = instance
        socketDevice = vm.socketDevices.first as? VZVirtioSocketDevice
        // A client that goes away must not take the VM down with a SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
    }

    /// Opens the ports in the instance's settings, and follows changes to its config file
    /// from then on, so a port added in the manager works at once.
    func start() {
        // Read again: the settings may have changed while the disk image was prepared.
        let current = (try? Instance.load(name: instance.name)) ?? instance
        apply(current.settings.portForwards)
        let descriptor = open(instance.directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.reload() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watcher = source
    }

    func stop() {
        watcher?.cancel()
        watcher = nil
        apply([])
        try? FileManager.default.removeItem(at: instance.portForwardStatusURL)
    }

    private func reload() {
        guard let current = try? Instance.load(name: instance.name) else { return }
        if current.settings.portForwards != applied { apply(current.settings.portForwards) }
    }

    private func apply(_ rules: [PortForward]) {
        applied = rules
        // Listeners whose rule is unchanged stay, so connections to them are not refused
        // while another rule is edited.
        var kept: [Listener] = []
        for listener in listeners {
            if rules.contains(listener.rule) {
                kept.append(listener)
            } else {
                listener.sources.forEach { $0.cancel() }
                log("Port forwarding: closed Mac port \(listener.rule.hostPort)")
            }
        }
        listeners = kept
        // The closed sockets are released on the queue. Wait for that, so a port whose
        // rule changed can be opened again below.
        queue.sync {}
        status.removeAll { entry in !rules.contains { $0.hostPort == entry.hostPort } }

        var seen = Set<Int>()
        for rule in rules {
            guard seen.insert(rule.hostPort).inserted else { continue }
            if listeners.contains(where: { $0.rule == rule }) { continue }
            status.removeAll { $0.hostPort == rule.hostPort }
            do {
                listeners.append(Listener(rule: rule, sources: try listen(rule)))
                status.append(PortForwardStatus(hostPort: rule.hostPort, error: nil))
                log(
                    "Port forwarding: Mac port \(rule.hostPort)"
                        + (rule.anyAddress ? " (all addresses)" : "")
                        + " goes to guest port \(rule.guestPort)")
            } catch {
                status.append(
                    PortForwardStatus(hostPort: rule.hostPort, error: error.localizedDescription))
                log("Port forwarding: Mac port \(rule.hostPort): \(error.localizedDescription)")
            }
        }
        if let data = try? JSONEncoder().encode(status) {
            try? data.write(to: instance.portForwardStatusURL, options: .atomic)
        }
    }

    // MARK: Listening

    /// One socket for IPv4 and one for IPv6, because `localhost` can mean either.
    private func listen(_ rule: PortForward) throws -> [DispatchSourceRead] {
        guard (1...65535).contains(rule.hostPort), (1...65535).contains(rule.guestPort) else {
            throw TopworkError("Ports go from 1 to 65535.")
        }
        var sources: [DispatchSourceRead] = []
        var firstError: Error?
        for family in [AF_INET, AF_INET6] {
            do {
                let descriptor = try Self.listeningSocket(
                    family: family, port: UInt16(rule.hostPort), anyAddress: rule.anyAddress)
                let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
                source.setEventHandler { [weak self] in
                    let client = accept(descriptor, nil, nil)
                    if client >= 0 { self?.forward(client, to: rule.guestPort) }
                }
                source.setCancelHandler { close(descriptor) }
                source.resume()
                sources.append(source)
            } catch {
                // IPv4 decides: a Mac without IPv6 on loopback still forwards.
                if family == AF_INET { firstError = error }
            }
        }
        if let firstError {
            sources.forEach { $0.cancel() }
            throw firstError
        }
        return sources
    }

    private static func listeningSocket(family: Int32, port: UInt16, anyAddress: Bool) throws
        -> Int32
    {
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw TopworkError(String(cString: strerror(errno))) }
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        let result: Int32
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = anyAddress ? INADDR_ANY : INADDR_LOOPBACK.bigEndian
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        } else {
            setsockopt(
                descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            address.sin6_addr = anyAddress ? in6addr_any : in6addr_loopback
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        guard result == 0, Darwin.listen(descriptor, 64) == 0 else {
            let code = errno
            close(descriptor)
            switch code {
            case EADDRINUSE: throw TopworkError("Another program on the Mac is using this port.")
            case EACCES:
                throw TopworkError(
                    port < 1024 && !anyAddress
                        ? "macOS opens ports below 1024 only when other computers may connect."
                        : "macOS does not let the app open this port.")
            default: throw TopworkError(String(cString: strerror(code)))
            }
        }
        return descriptor
    }

    // MARK: One connection

    private func forward(_ client: Int32, to guestPort: Int) {
        DispatchQueue.main.async { [self] in
            guard let socketDevice else {
                queue.async { self.forwardOverNetwork(client, to: guestPort) }
                return
            }
            socketDevice.connect(toPort: Self.guestPort) { result in
                switch result {
                case .success(let connection):
                    Thread.detachNewThread {
                        self.forwardOverSocket(client, connection: connection, to: guestPort)
                    }
                case .failure:
                    // No agent listening there: an older guest, or the agent is not up yet.
                    self.queue.async { self.forwardOverNetwork(client, to: guestPort) }
                }
            }
        }
    }

    /// Asks the agent for the port, then copies. The agent answers `ok` or says why not.
    private func forwardOverSocket(
        _ client: Int32, connection: VZVirtioSocketConnection, to guestPort: Int
    ) {
        let guest = connection.fileDescriptor
        Self.makeBlocking(guest)
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(guest, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let request = Array("connect \(guestPort)\n".utf8)
        var reply = [UInt8]()
        var byte: UInt8 = 0
        if write(guest, request, request.count) == request.count {
            while reply.count < 200, read(guest, &byte, 1) == 1, byte != UInt8(ascii: "\n") {
                reply.append(byte)
            }
        }
        guard String(decoding: reply, as: UTF8.self) == "ok" else {
            // Nothing listens on that port in the guest: the client sees the connection close.
            close(client)
            connection.close()
            return
        }
        timeout = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(guest, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        Self.relay(client, guest) { connection.close() }
    }

    private func forwardOverNetwork(_ client: Int32, to guestPort: Int) {
        for address in GuestAddress.candidates(for: instance) {
            let guest = Self.connect(to: address, port: UInt16(guestPort))
            if guest >= 0 {
                Thread.detachNewThread { Self.relay(client, guest) { close(guest) } }
                return
            }
        }
        close(client)
    }

    private static func connect(to address: String, port: UInt16) -> Int32 {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &target.sin_addr) == 1 else { return -1 }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return -1 }
        // A guest that is down must not hold the client for the system's long default.
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(
            descriptor, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &timeout.tv_sec,
            socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            close(descriptor)
            return -1
        }
        return descriptor
    }

    private static func makeBlocking(_ descriptor: Int32) {
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0, flags & O_NONBLOCK != 0 { _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) }
    }

    /// Copies both ways until both sides are done. `closeGuest` releases the guest side;
    /// the client's descriptor is closed here.
    private static func relay(_ client: Int32, _ guest: Int32, closeGuest: @escaping () -> Void) {
        makeBlocking(client)
        let done = DispatchGroup()
        for (from, to) in [(client, guest), (guest, client)] {
            done.enter()
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                copying: while true {
                    let count = read(from, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    if count <= 0 { break }
                    var sent = 0
                    while sent < count {
                        let written = buffer.withUnsafeBytes {
                            write(to, $0.baseAddress! + sent, count - sent)
                        }
                        if written < 0 && errno == EINTR { continue }
                        if written <= 0 { break copying }
                        sent += written
                    }
                }
                // Passes the end of this direction on, and wakes the other direction's
                // read if this one stopped on an error.
                shutdown(to, SHUT_WR)
                shutdown(from, SHUT_RD)
                done.leave()
            }
        }
        done.notify(queue: .global()) {
            close(client)
            closeGuest()
        }
    }
}

/// What the VM's process tells the manager about a forwarded port.
struct PortForwardStatus: Codable, Equatable {
    var hostPort: Int
    /// nil when the Mac's port is open.
    var error: String?
}

/// The guest's addresses on the Mac's NAT network, from the DHCP server's lease file,
/// most likely first.
enum GuestAddress {
    static func candidates(for instance: Instance) -> [String] {
        guard let mac = instance.settings.macAddress?.lowercased(),
            let text = try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8)
        else { return [] }
        // The lease file drops leading zeros in each octet (52:54:00:0a is 52:54:0:a).
        let short = mac.split(separator: ":").map { part -> String in
            let trimmed = part.drop { $0 == "0" }
            return trimmed.isEmpty ? "0" : String(trimmed)
        }.joined(separator: ":")
        // systemd-networkd identifies itself with a DUID, not the MAC address, so such a
        // lease only matches by host name.
        let hostName = "desktop-\(instance.name)"

        var byMAC: [String] = []
        var byName: [String] = []
        var name = ""
        var address = ""
        var hardware = ""
        for line in text.split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("name=") {
                name = String(line.dropFirst(5))
            } else if line.hasPrefix("ip_address=") {
                address = String(line.dropFirst(11))
            } else if line.hasPrefix("hw_address=") {
                hardware = String(line.dropFirst(11))
            } else if line == "}" {
                if hardware == "1,\(short)" {
                    byMAC.append(address)
                } else if name == hostName {
                    byName.append(address)
                }
                name = ""
                address = ""
                hardware = ""
            }
        }
        return byMAC + byName
    }
}
