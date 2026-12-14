import AppKit
import Foundation

/// The functions of Topwork for scripts and agents: virtual machines are listed, started
/// and stopped, commands are run in Ubuntu, and Linux windows are listed and pictured.
/// The command line (`--list`, `--exec` …) and the MCP server (`--mcp`) both use them.
///
/// Requests to a running virtual machine go to its process through a request file and
/// come back through an answer file (`LinuxApps.answerAgent`).
enum AgentTools {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    // MARK: Virtual machines

    static func describe(_ name: String) -> [String: Any]? {
        guard let instance = try? Instance.load(name: name) else { return nil }
        let files = FileManager.default
        let running = InstanceStore.runningPID(name) != nil
        let ready = running && files.fileExists(atPath: instance.readyURL.path)
        var entry: [String: Any] = [
            "name": name,
            "ubuntu": instance.settings.release == "noble" ? "24.04" : "26.04",
            "state": !running ? "stopped" : ready ? "ready" : "starting",
            "gpu_acceleration": instance.settings.customGPUIsAccelerated,
        ]
        if running {
            entry["mode"] = files.fileExists(atPath: instance.desktopShownURL.path) ? "full-desktop" : "apps-only"
        }
        let atRoot = instance.shareIsRoot
        entry["shared_folders"] = instance.shares.map { share in
            [
                "mac_path": share.url.path,
                "ubuntu_path": atRoot ? "/mnt/host" : "/mnt/host/" + share.name,
                "read_only": share.readOnly,
            ] as [String: Any]
        }
        return entry
    }

    static func list() -> [[String: Any]] { InstanceStore.names().compactMap(describe) }

    private static func load(_ name: String) throws -> Instance {
        guard InstanceStore.exists(name), let instance = try? Instance.load(name: name) else {
            throw Failure("There is no virtual machine named “\(name)”. Existing: \(InstanceStore.names().joined(separator: ", ")).")
        }
        return instance
    }

    /// Starts a stopped virtual machine and waits until Ubuntu answers.
    static func start(_ name: String, desktop: Bool, wait: TimeInterval) throws -> [String: Any] {
        let instance = try load(name)
        if InstanceStore.runningPID(name) == nil {
            try InstanceStore.growDiskIfNeeded(instance)
            try VMLauncher.start(name, programsOnly: !desktop)
            RunLoop.main.run(until: Date().addingTimeInterval(2))
        } else if desktop, !FileManager.default.fileExists(atPath: instance.desktopShownURL.path) {
            try LinuxApps.post("desktop", to: instance)
        }
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if InstanceStore.runningPID(name) != nil, FileManager.default.fileExists(atPath: instance.readyURL.path) {
                return describe(name) ?? [:]
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        }
        if InstanceStore.runningPID(name) == nil {
            throw Failure("“\(name)” did not start. Its log is \(instance.directory.path)/vm.log.")
        }
        throw Failure("“\(name)” is starting and Ubuntu has not answered after \(Int(wait)) seconds. The first start of a new virtual machine takes several minutes; ask again.")
    }

    /// Asks Ubuntu to shut down and waits for the end of the process.
    static func stop(_ name: String, wait: TimeInterval) throws -> [String: Any] {
        _ = try load(name)
        guard let pid = InstanceStore.runningPID(name) else { return describe(name) ?? [:] }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline, InstanceStore.runningPID(name) != nil { usleep(300_000) }
        return describe(name) ?? [:]
    }

    /// Creates a virtual machine as the New sheet does and starts it. The first virtual
    /// machine of an Ubuntu release takes 8 to 15 minutes, later ones about a minute.
    static func create(name: String, release: String, folder: String?, readOnly: Bool) throws -> [String: Any] {
        guard InstanceStore.isValidName(name) else {
            throw Failure("A name has lowercase letters, digits and dashes, at most 40 characters.")
        }
        guard !InstanceStore.exists(name) else { throw Failure("A virtual machine named “\(name)” exists.") }
        guard let executable = Bundle.main.executablePath else { throw Failure("No executable path.") }
        var arguments = ["--create", name, "--release=\(release)", "--apps-only"]
        if let folder {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw Failure("No such folder on the Mac: \(folder)")
            }
            arguments += ["--sharing=folders", readOnly ? "--read-only=\(folder)" : folder]
        } else {
            arguments.append("--sharing=none")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let said = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure("The virtual machine was not created. \(said.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        var entry = describe(name) ?? ["name": name]
        entry["note"] = "The virtual machine is starting. Its first start installs Ubuntu and takes several minutes; start_vm waits for it."
        return entry
    }

    // MARK: Requests to a running virtual machine

    /// Sends a request to the process of a running virtual machine and waits for its answer.
    static func request(
        _ instance: Instance, _ verb: String, _ payload: [String: Any] = [:], wait: TimeInterval = 30
    ) throws -> [String: Any] {
        guard InstanceStore.runningPID(instance.name) != nil else {
            throw Failure("“\(instance.name)” is not running. Start it first.")
        }
        let id = UUID().uuidString
        let body = try JSONSerialization.data(withJSONObject: payload).base64EncodedString()
        let url = LinuxApps.answerURL(instance, id: id)
        try LinuxApps.post("agent\t\(id)\t\(verb)\t\(body)", to: instance)
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if let data = try? Data(contentsOf: url) {
                try? FileManager.default.removeItem(at: url)
                guard let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    throw Failure("The answer of the virtual machine could not be read.")
                }
                if let error = answer["error"] as? String { throw Failure(error) }
                return answer
            }
            if InstanceStore.runningPID(instance.name) == nil { throw Failure("“\(instance.name)” stopped.") }
            usleep(50_000)
        }
        throw Failure("“\(instance.name)” did not answer within \(Int(wait)) seconds.")
    }

    /// Runs a command with bash in Ubuntu, as the user of the desktop. A stopped virtual
    /// machine is started in Apps-only mode first.
    static func exec(_ name: String, command: String, cwd: String?, timeout: Double, stdin: String? = nil) throws -> [String: Any] {
        let instance = try load(name)
        guard instance.settings.customGPUIsAccelerated else {
            throw Failure("Commands are run through the app support of Ubuntu, which requires GPU acceleration on “\(name)”.")
        }
        if InstanceStore.runningPID(name) == nil || !FileManager.default.fileExists(atPath: instance.readyURL.path) {
            _ = try start(name, desktop: false, wait: 900)
        }
        var payload: [String: Any] = ["command": command, "timeout": timeout]
        if let cwd { payload["cwd"] = cwd }
        if let stdin { payload["stdin"] = stdin }
        return try request(instance, "exec", payload, wait: timeout + 40)
    }

    static func windows(_ name: String) throws -> [[String: Any]] {
        (try request(load(name), "windows")["windows"] as? [[String: Any]]) ?? []
    }

    /// A picture of one Linux window, or of the desktop window when no window is named.
    static func screenshot(_ name: String, window: Int?, to path: String) throws -> [String: Any] {
        var payload: [String: Any] = ["path": path]
        if let window { payload["window"] = window }
        return try request(load(name), "screenshot", payload)
    }

    /// Opens a Linux program as a Mac window and waits for a new window.
    static func open(_ name: String, command: String, wait: TimeInterval) throws -> [String: Any] {
        let instance = try load(name)
        if InstanceStore.runningPID(name) == nil || !FileManager.default.fileExists(atPath: instance.readyURL.path) {
            _ = try start(name, desktop: false, wait: 900)
        }
        let before = Set(try windows(name).compactMap { $0["id"] as? Int })
        try LinuxApps.post("open \(command)", to: instance)
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            usleep(500_000)
            let new = try windows(name).filter { !before.contains($0["id"] as? Int ?? -1) }
            if !new.isEmpty {
                // A splash window may come first; the list settles a moment later.
                usleep(1_000_000)
                return ["windows": try windows(name).filter { !before.contains($0["id"] as? Int ?? -1) }]
            }
        }
        return ["windows": [], "note": "No new window after \(Int(wait)) seconds. The program may have ended; run it with run_command to read its error output."]
    }

    static func forward(_ name: String, guestPort: Int, hostPort: Int?) throws -> [String: Any] {
        _ = try load(name)
        return try MainActor.assumeIsolated {
            let model = ManagerModel(polling: false)
            model.forwardGuestPort = String(guestPort)
            model.forwardHostPort = hostPort.map(String.init) ?? ""
            guard let item = model.items.first(where: { $0.id == name }),
                let draft = model.forwardDraft(for: item.instance.settings)
            else { throw Failure("The port is not a number from 1 to 65535, or the Mac port is already forwarded.") }
            model.addForward(to: name)
            if let message = model.errorMessage { throw Failure(message) }
            return ["ubuntu_port": guestPort, "mac_address": "localhost:\(draft.hostPort)"]
        }
    }

    // MARK: Command line

    static func printJSON(_ object: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    /// Runs the verb in `arguments` if it is one of these; returns nil if it is not.
    static func runCommandLine(_ arguments: [String]) -> Int32? {
        guard arguments.count >= 2 else { return nil }
        let verb = arguments[1]
        let rest = Array(arguments.dropFirst(2))
        func option(_ prefix: String) -> String? {
            rest.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        do {
            switch verb {
            case "--list":
                printJSON(list())
            case "--start" where !rest.isEmpty:
                printJSON(try start(rest[0], desktop: rest.contains("--desktop"), wait: 900))
            case "--stop" where !rest.isEmpty:
                printJSON(try stop(rest[0], wait: 120))
            case "--exec" where rest.count >= 2:
                // --exec <vm> [--cwd=<folder>] [--timeout=<seconds>] -- <command>
                let words = rest.firstIndex(of: "--").map { Array(rest[($0 + 1)...]) }
                    ?? Array(rest.dropFirst().filter { !$0.hasPrefix("--cwd=") && !$0.hasPrefix("--timeout=") })
                let answer = try exec(
                    rest[0], command: words.joined(separator: " "), cwd: option("--cwd="),
                    timeout: option("--timeout=").flatMap(Double.init) ?? 120)
                FileHandle.standardOutput.write(Data((answer["stdout"] as? String ?? "").utf8))
                FileHandle.standardError.write(Data((answer["stderr"] as? String ?? "").utf8))
                if answer["timed_out"] as? Bool == true {
                    FileHandle.standardError.write(Data("Topwork: the command was ended after its timeout.\n".utf8))
                    return 124
                }
                return Int32(truncatingIfNeeded: answer["exit"] as? Int ?? 1) & 0xff
            case "--windows" where !rest.isEmpty:
                printJSON(try windows(rest[0]))
            case "--screenshot" where rest.count >= 2:
                // --screenshot <vm> <png> [window id]
                let path = URL(fileURLWithPath: rest[1]).standardizedFileURL.path
                printJSON(try screenshot(rest[0], window: rest.count > 2 ? Int(rest[2]) : nil, to: path))
            case "--mcp":
                MCPServer().run()
            default:
                return nil
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("Topwork: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}

/// A Model Context Protocol server on standard input and output (`Topwork --mcp`), one JSON
/// message per line. It gives an agent the functions of `AgentTools` as tools.
final class MCPServer {
    private struct Tool {
        let name: String
        let description: String
        let properties: [String: Any]
        let required: [String]
        let call: ([String: Any]) throws -> [[String: Any]]
    }

    private static func text(_ object: Any) -> [[String: Any]] {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return [["type": "text", "text": String(data: data, encoding: .utf8) ?? ""]]
    }

    private static func string(_ arguments: [String: Any], _ key: String) throws -> String {
        guard let value = arguments[key] as? String, !value.isEmpty else {
            throw AgentTools.Failure("The argument “\(key)” is required.")
        }
        return value
    }

    private static func number(_ arguments: [String: Any], _ key: String) -> Double? {
        (arguments[key] as? NSNumber)?.doubleValue ?? (arguments[key] as? String).flatMap(Double.init)
    }

    private static let vm: [String: Any] = ["type": "string", "description": "Name of the virtual machine, from list_vms."]

    private let tools: [Tool] = [
        Tool(
            name: "list_vms",
            description: "Lists the Ubuntu virtual machines of Topwork on this Mac: name, Ubuntu release, state (stopped, starting, ready), mode, and the folders of the Mac that each one shares with their paths in Ubuntu.",
            properties: [:], required: [],
            call: { _ in text(AgentTools.list()) }),
        Tool(
            name: "create_vm",
            description: "Creates an Ubuntu virtual machine with GPU acceleration and starts it in apps-only mode. The first virtual machine of an Ubuntu release takes 8 to 15 minutes, later ones about a minute; call start_vm afterwards to wait until it is ready. Share the project folder to build and run its files in Ubuntu: a single shared folder appears at /mnt/host.",
            properties: [
                "name": ["type": "string", "description": "Lowercase letters, digits and dashes."],
                "ubuntu": ["type": "string", "enum": ["26.04", "24.04"], "description": "Ubuntu release. Default 26.04."],
                "shared_folder": ["type": "string", "description": "Absolute path of one folder of the Mac to share. Without it nothing is shared."],
                "read_only": ["type": "boolean", "description": "Ubuntu can read the shared folder and cannot change it. Default false."],
            ],
            required: ["name"],
            call: { arguments in
                text(try AgentTools.create(
                    name: try string(arguments, "name"),
                    release: (arguments["ubuntu"] as? String) == "24.04" ? "noble" : "resolute",
                    folder: arguments["shared_folder"] as? String, readOnly: arguments["read_only"] as? Bool ?? false))
            }),
        Tool(
            name: "start_vm",
            description: "Starts a virtual machine and waits until Ubuntu is ready. Mode apps-only (default) shows no desktop window: Linux programs open as Mac windows. Mode full-desktop opens the Ubuntu desktop in a window. Also used to wait for a virtual machine that is starting.",
            properties: [
                "name": vm,
                "mode": ["type": "string", "enum": ["apps-only", "full-desktop"]],
                "wait_seconds": ["type": "number", "description": "Default 300."],
            ],
            required: ["name"],
            call: { arguments in
                text(try AgentTools.start(
                    try string(arguments, "name"), desktop: arguments["mode"] as? String == "full-desktop",
                    wait: number(arguments, "wait_seconds") ?? 300))
            }),
        Tool(
            name: "stop_vm",
            description: "Shuts Ubuntu down and stops the virtual machine. Its disk is kept.",
            properties: ["name": vm], required: ["name"],
            call: { arguments in text(try AgentTools.stop(try string(arguments, "name"), wait: 120)) }),
        Tool(
            name: "run_command",
            description: "Runs a shell command with bash in Ubuntu as the user ubuntu (sudo works without a password) and returns exit status, output and error output. A stopped virtual machine is started first. Use it to install packages, build and test. Each call is a new shell: state is kept in files, not in variables. Output is cut to its last 200,000 characters. For a program with a window use open_app instead.",
            properties: [
                "name": vm,
                "command": ["type": "string"],
                "cwd": ["type": "string", "description": "Folder in Ubuntu. Default: the home folder. A shared folder of the Mac is under /mnt/host (see list_vms)."],
                "timeout_seconds": ["type": "number", "description": "Default 120, at most 3600. The command is ended after it."],
                "stdin": ["type": "string", "description": "Text given to the command on standard input."],
            ],
            required: ["name", "command"],
            call: { arguments in
                text(try AgentTools.exec(
                    try string(arguments, "name"), command: try string(arguments, "command"),
                    cwd: arguments["cwd"] as? String, timeout: number(arguments, "timeout_seconds") ?? 120,
                    stdin: arguments["stdin"] as? String))
            }),
        Tool(
            name: "open_app",
            description: "Opens a graphical Linux program as a Mac window (Wayland; programs that work only with X11 do not open) and returns the windows that appeared, with their ids for screenshot. The command is a shell command line, for example “gnome-text-editor /mnt/host/notes.txt” or “python3 /mnt/host/app.py”.",
            properties: [
                "name": vm,
                "command": ["type": "string"],
                "wait_seconds": ["type": "number", "description": "How long to wait for a window. Default 20."],
            ],
            required: ["name", "command"],
            call: { arguments in
                text(try AgentTools.open(
                    try string(arguments, "name"), command: try string(arguments, "command"),
                    wait: number(arguments, "wait_seconds") ?? 20))
            }),
        Tool(
            name: "list_windows",
            description: "Lists the Linux windows that are open as Mac windows: id, title and size in points.",
            properties: ["name": vm], required: ["name"],
            call: { arguments in text(try AgentTools.windows(try string(arguments, "name"))) }),
        Tool(
            name: "screenshot",
            description: "Returns a picture of one Linux window (window_id from open_app or list_windows), or of the whole Ubuntu desktop when no window is named and the virtual machine is in full-desktop mode. Use it to check what a graphical program shows.",
            properties: [
                "name": vm,
                "window_id": ["type": "integer"],
            ],
            required: ["name"],
            call: { arguments in
                let name = try string(arguments, "name")
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("topwork-\(UUID().uuidString).png")
                defer { try? FileManager.default.removeItem(at: file) }
                let answer = try AgentTools.screenshot(
                    name, window: number(arguments, "window_id").map(Int.init), to: file.path)
                guard let png = MCPServer.pictureForAgent(file) else {
                    throw AgentTools.Failure("The picture could not be read.")
                }
                var note = answer
                note["path"] = nil
                return [["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"]] + text(note)
            }),
        Tool(
            name: "forward_port",
            description: "Makes a TCP port of Ubuntu reachable on the Mac at localhost, for example a web server under development. The forward is kept for the virtual machine.",
            properties: [
                "name": vm,
                "ubuntu_port": ["type": "integer"],
                "mac_port": ["type": "integer", "description": "Default: the same number."],
            ],
            required: ["name", "ubuntu_port"],
            call: { arguments in
                guard let port = number(arguments, "ubuntu_port") else { throw AgentTools.Failure("The argument “ubuntu_port” is required.") }
                return text(try AgentTools.forward(
                    try string(arguments, "name"), guestPort: Int(port), hostPort: number(arguments, "mac_port").map(Int.init)))
            }),
    ]

    /// The picture as PNG, at most 1,600 pixels wide: a Retina window is halved.
    static func pictureForAgent(_ file: URL) -> Data? {
        guard let data = try? Data(contentsOf: file), let bitmap = NSBitmapImageRep(data: data) else { return nil }
        guard bitmap.pixelsWide > 1600, let image = bitmap.cgImage else { return data }
        let scale = 1600.0 / Double(bitmap.pixelsWide)
        let width = 1600, height = max(1, Int(Double(bitmap.pixelsHigh) * scale))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return data }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let small = context.makeImage() else { return data }
        return NSBitmapImageRep(cgImage: small).representation(using: .png, properties: [:]) ?? data
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    private func handle(_ message: [String: Any]) {
        let method = message["method"] as? String ?? ""
        let parameters = message["params"] as? [String: Any] ?? [:]
        // A message without an id is a notification and gets no answer.
        guard let id = message["id"] else { return }
        func result(_ value: [String: Any]) { send(["jsonrpc": "2.0", "id": id, "result": value]) }
        switch method {
        case "initialize":
            result([
                "protocolVersion": parameters["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": [
                    "name": "topwork",
                    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
                ],
                "instructions": "Topwork runs Ubuntu virtual machines on this Mac. Use it to build, run and look at software for Ubuntu or Linux: run_command for the shell, open_app and screenshot for programs with a window. Start with list_vms. Work in a virtual machine that shares the project folder; ask the user before creating one.",
            ])
        case "ping":
            result([:])
        case "tools/list":
            result(["tools": tools.map { tool in
                [
                    "name": tool.name, "description": tool.description,
                    "inputSchema": ["type": "object", "properties": tool.properties, "required": tool.required],
                ] as [String: Any]
            }])
        case "tools/call":
            guard let tool = tools.first(where: { $0.name == parameters["name"] as? String }) else {
                return send(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Unknown tool"]])
            }
            do {
                result(["content": try tool.call(parameters["arguments"] as? [String: Any] ?? [:]), "isError": false])
            } catch {
                result(["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
            }
        default:
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
        }
    }

    func run() {
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty, let data = line.data(using: .utf8),
                let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            handle(message)
        }
    }
}
