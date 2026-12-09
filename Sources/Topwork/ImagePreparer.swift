import CryptoKit
import Foundation

/// Creates the instance's disk and cloud-init seed ISO if they do not exist yet.
struct ImagePreparer {
    let instance: Instance
    /// Called with a short status line, from any thread.
    let status: (String) -> Void

    private var fm: FileManager { .default }

    /// The desktop base image of an Ubuntu release, whether or not it exists yet.
    static func baseImageURL(release: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Topwork/\(release)-desktop-base-\(baseVersion).raw")
    }

    /// Days since the base image of the release was built; nil when there is none.
    static func baseImageAgeInDays(release: String) -> Int? {
        let path = baseImageURL(release: release).path
        guard let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        else { return nil }
        return max(0, Int(Date().timeIntervalSince(date) / 86400))
    }

    /// Removes the base image, so that the next virtual machine of the release builds a new
    /// one with current packages. Disks made from it are independent copies. Left alone
    /// while a virtual machine is building it.
    static func discardBaseImage(release: String) {
        let base = baseImageURL(release: release)
        guard !FileManager.default.fileExists(atPath: base.appendingPathExtension("building").path) else { return }
        try? FileManager.default.removeItem(at: base)
    }

    private var cacheDirectory: URL {
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Topwork", isDirectory: true)
    }

    func prepare() async throws {
        let hdiutil = try Tools.find("hdiutil", hint: "It ships with macOS at /usr/bin/hdiutil.")

        // A disk or seed named in the config file comes from elsewhere. Never create those here.
        if instance.settings.diskPath != nil, !fm.fileExists(atPath: instance.diskURL.path) {
            throw TopworkError("The disk in config.json does not exist: \(instance.diskURL.path)")
        }
        if instance.settings.seedPath != nil, !fm.fileExists(atPath: instance.seedISOURL.path) {
            throw TopworkError("The seed ISO in config.json does not exist: \(instance.seedISOURL.path)")
        }

        if !fm.fileExists(atPath: instance.diskURL.path) {
            let base = try await desktopBaseImage(hdiutil: hdiutil)
            try createDisk(cloning: base)
        }
        if !fm.fileExists(atPath: instance.seedISOURL.path) {
            try createSeedISO(hdiutil: hdiutil)
        }
    }

    // MARK: Cloud image

    private func cachedCloudImage() async throws -> URL {
        let release = instance.settings.release
        let fileName = "\(release)-server-cloudimg-arm64.img"
        let base = URL(string: "https://cloud-images.ubuntu.com/\(release)/current/")!
        let cached = cacheDirectory.appendingPathComponent(fileName)
        if fm.fileExists(atPath: cached.path) {
            log("Using cached cloud image \(cached.path)")
            return cached
        }
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        status("Downloading Ubuntu \(release) arm64 cloud image…")
        let downloaded = try await Downloader().download(base.appendingPathComponent(fileName)) {
            fraction in
            status("Downloading Ubuntu \(release) arm64 cloud image… \(Int(fraction * 100))%")
        }
        defer { try? fm.removeItem(at: downloaded) }

        status("Verifying the image checksum…")
        let (sums, _) = try await URLSession.shared.data(
            from: base.appendingPathComponent("SHA256SUMS"))
        let expected = String(decoding: sums, as: UTF8.self)
            .split(separator: "\n")
            .first { $0.hasSuffix(fileName) }?
            .split(separator: " ").first.map(String.init)
        guard let expected else {
            throw TopworkError("SHA256SUMS at \(base) has no entry for \(fileName)")
        }
        let actual = try sha256(of: downloaded)
        guard actual == expected else {
            throw TopworkError("Checksum mismatch for \(fileName): expected \(expected), got \(actual)")
        }
        try fm.moveItem(at: downloaded, to: cached)
        return cached
    }

    private func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Desktop base image

    /// Size of the base image. A virtual machine's disk can be larger, never smaller.
    static let baseDiskGiB = 12

    /// From this age on, the New sheet offers to build the base image again.
    static let baseImageRefreshDays = 30

    /// The number goes up when what the base image holds changes. 2: program support. 3: keyring stand-in, no crash-dump reservation, compressed swap.
    static let baseVersion = 5

    /// The cloud image with the desktop installed and nothing personal on it. Installing
    /// takes 10 minutes or more, so it is done once per Ubuntu release and kept; every new
    /// virtual machine then starts as a copy, which on APFS is made at once and takes no
    /// space until the copy changes.
    private func desktopBaseImage(hdiutil: String) async throws -> URL {
        let release = instance.settings.release
        let base = Self.baseImageURL(release: release)
        let marker = base.appendingPathExtension("building")

        // Another virtual machine may be building it right now. Then wait for that one.
        while !fm.fileExists(atPath: base.path),
            let owner = (try? String(contentsOf: marker, encoding: .utf8)).flatMap({ Int32($0) }),
            owner != getpid(), kill(owner, 0) == 0
        {
            status("Waiting for the Ubuntu desktop base image, which another virtual machine is building…")
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }
        if fm.fileExists(atPath: base.path) {
            log("Using the desktop base image \(base.path)")
            return base
        }

        let image = try await cachedCloudImage()
        try "\(getpid())".write(to: marker, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: marker) }

        let scratch = fm.temporaryDirectory
            .appendingPathComponent("topwork-base-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let partial = base.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)
        defer { try? fm.removeItem(at: partial) }

        status("Preparing the Ubuntu desktop base image…")
        try QCOW2.convert(image, toRaw: partial) { _ in }
        let handle = try FileHandle(forWritingTo: partial)
        try handle.truncate(atOffset: UInt64(Self.baseDiskGiB) << 30)
        try handle.close()

        let seed = scratch.appendingPathComponent("seed.iso")
        let userData = try guestResource("template-user-data.yaml")
            .replacingOccurrences(
                of: "@@PROGRAMS_INSTALL_B64@@", with: try programsBase64("install-base.sh"))
            .replacingOccurrences(
                of: "@@PROGRAMS_INSTALL_USER_B64@@", with: try programsBase64("install.sh"))
            .replacingOccurrences(of: "@@PROGRAMS_AUDIO_B64@@", with: try programsBase64("install-audio.sh"))
            .replacingOccurrences(of: "@@PROGRAMS_DISPLAY_INSTALL_B64@@", with: try programsBase64("install-display.sh"))
            .replacingOccurrences(of: "@@PROGRAMS_HOST_INSTALL_B64@@", with: try programsBase64("install-host.sh"))
            .replacingOccurrences(of: "@@PROGRAMS_AUTH_INSTALL_B64@@", with: try programsBase64("install-auth.sh"))
            .replacingOccurrences(of: "@@PROGRAMS_AUTH_B64@@", with: try programsBase64("programs-auth.py"))
            .replacingOccurrences(of: "@@PROGRAMS_RUNNER_B64@@", with: try programsBase64("programs-runner.py"))
            .replacingOccurrences(
                of: "@@PROGRAMS_KEYRING_B64@@", with: try programsBase64("programs-keyring.py"))
            .replacingOccurrences(of: "@@PROGRAMS_NOTIFY_B64@@", with: try programsBase64("programs-notify.py"))
            .replacingOccurrences(
                of: "@@PROGRAMS_PATCH_B64@@", with: try programsBase64("wdcomp-gpu.patch"))
        try makeSeedISO(
            userData: userData, hostName: "topwork-base",
            at: seed, hdiutil: hdiutil)

        // Kept after a failure too: it says what went wrong inside the guest.
        let console = cacheDirectory.appendingPathComponent("\(release)-desktop-base.log")
        let started = Date()
        let progress = Task {
            while !Task.isCancelled {
                let minutes = Int(Date().timeIntervalSince(started) / 60)
                status(
                    "Installing the Ubuntu desktop. This happens once; later virtual machines "
                        + "start from a copy. \(minutes) min so far, usually 10 to 15.")
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
        }
        defer { progress.cancel() }
        log("Building the desktop base image; guest console in \(console.path)")
        try await BaseImageBuilder().run(disk: partial, seed: seed, console: console, scratch: scratch)

        let output = (try? String(decoding: Data(contentsOf: console), as: UTF8.self)) ?? ""
        guard output.contains("TOPWORK-BASE-OK") else {
            let what = output.contains("TOPWORK-PROGRAMS-FAILED") ? "program support" : "the Ubuntu desktop"
            throw TopworkError(
                "Installing \(what) failed. The guest's messages are in \(console.path).")
        }
        try fm.moveItem(at: partial, to: base)
        // Earlier base images are no longer used. Disks made from them do not depend on them.
        for version in 1..<Self.baseVersion {
            try? fm.removeItem(
                at: cacheDirectory.appendingPathComponent("\(release)-desktop-base-\(version).raw"))
        }
        log("Desktop base image ready after \(Int(Date().timeIntervalSince(started))) s")
        return base
    }

    // MARK: Disk

    private func createDisk(cloning base: URL) throws {
        status("Creating the disk…")
        let partial = instance.diskURL.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)
        // A clone on APFS: made at once, sharing the base image's blocks until they change.
        if clonefile(base.path, partial.path, 0) != 0 {
            log("No clone (\(String(cString: strerror(errno)))), copying the base image instead")
            try fm.copyItem(at: base, to: partial)
        }

        // Growing a raw image is a truncate. The file stays sparse on APFS, and cloud-init's
        // growpart extends the root partition on first boot (same approach as Multipass).
        let size = UInt64(instance.settings.diskGiB) << 30
        let handle = try FileHandle(forWritingTo: partial)
        let current = try handle.seekToEnd()
        if size > current {
            try handle.truncate(atOffset: size)
        }
        try handle.close()
        try fm.moveItem(at: partial, to: instance.diskURL)
        log("Created \(instance.diskURL.path) (\(max(instance.settings.diskGiB, Self.baseDiskGiB)) GiB, sparse)")
    }

    // MARK: Seed ISO

    private func createSeedISO(hdiutil: String) throws {
        status("Building the cloud-init seed ISO…")
        var userData = try guestResource("user-data.yaml")

        let password = try guestPassword()
        let keys = hostSSHKeys()
        if keys.isEmpty {
            log("Warning: no SSH public key in ~/.ssh, the guest will have no SSH access")
        }
        userData = userData
            .replacingOccurrences(of: "@@HOSTNAME@@", with: hostName)
            .replacingOccurrences(of: "@@PASSWORD@@", with: password.value)
            .replacingOccurrences(of: "@@PASSWORD_TYPE@@", with: password.isHash ? "hash" : "text")
            .replacingOccurrences(
                of: "@@SSH_KEYS@@", with: keys.map { "\"\($0)\"" }.joined(separator: ", "))
            .replacingOccurrences(of: "@@DISPLAY_SCALE@@", with: instance.settings.retina ? "2" : "1")
            .replacingOccurrences(
                of: "@@GPU_ACCELERATION@@", with: instance.settings.gpuAcceleration ? "1" : "0")
            .replacingOccurrences(of: "@@VULKAN@@", with: instance.settings.vulkan ? "1" : "0")
            .replacingOccurrences(of: "@@NATURAL_SCROLL@@", with: Self.macScrollsNaturally ? "true" : "false")
            .replacingOccurrences(
                of: "@@SCALE_HELPER_B64@@", with: try base64("topwork-scale.py"))
            .replacingOccurrences(
                of: "@@SCALE_AUTOSTART_B64@@", with: try base64("topwork-scale.desktop"))
            .replacingOccurrences(
                of: "@@SCALE_UNIT_B64@@", with: try base64("topwork-scale.service"))
            .replacingOccurrences(of: "@@DESKTOP_PATH_B64@@", with: try base64("topwork-desktop.path"))
            .replacingOccurrences(of: "@@DESKTOP_UNIT_B64@@", with: try base64("topwork-desktop.service"))
            .replacingOccurrences(of: "@@HALTING_B64@@", with: try base64("topwork-halting.py"))
            .replacingOccurrences(of: "@@AGENT_B64@@", with: try base64("topwork-agent.py"))
            .replacingOccurrences(
                of: "@@AGENT_UNIT_B64@@", with: try base64("topwork-agent.service"))
            .replacingOccurrences(
                of: "@@SESSION_AGENT_B64@@", with: try base64("topwork-session-agent.py"))
            .replacingOccurrences(
                of: "@@SESSION_AGENT_UNIT_B64@@",
                with: try base64("topwork-session-agent.service"))
            .replacingOccurrences(
                of: "@@POWEROFF_PATH_B64@@", with: try base64("topwork-poweroff.path"))
            .replacingOccurrences(
                of: "@@POWEROFF_UNIT_B64@@", with: try base64("topwork-poweroff.service"))

        try makeSeedISO(userData: userData, hostName: hostName, at: instance.seedISOURL, hdiutil: hdiutil)
    }

    private func makeSeedISO(userData: String, hostName: String, at url: URL, hdiutil: String) throws {
        let staging = fm.temporaryDirectory
            .appendingPathComponent("cidata-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        try userData.write(
            to: staging.appendingPathComponent("user-data"), atomically: true, encoding: .utf8)
        try "instance-id: \(hostName)-\(UUID().uuidString.lowercased())\nlocal-hostname: \(hostName)\n"
            .write(to: staging.appendingPathComponent("meta-data"), atomically: true, encoding: .utf8)

        // cloud-init's NoCloud source looks for a volume labelled "cidata".
        try Tools.run(
            hdiutil,
            ["makehybrid", "-iso", "-joliet", "-default-volume-name", "cidata", "-o", url.path, staging.path])
        // The ISO holds the guest password: its hash, or clear text if the app generated it.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func guestResource(_ name: String) throws -> String {
        try resource("guest/\(name)")
    }

    private func resource(_ path: String) throws -> String {
        // The VM helper app is nested in the main app, which holds the guest files.
        let main = Bundle.main.bundleURL
        let candidates = [
            Bundle.main.resourceURL,
            main.appendingPathComponent("../../Resources").standardizedFileURL,
        ]
        for directory in candidates.compactMap({ $0 }) {
            let url = directory.appendingPathComponent(path)
            if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        }
        throw TopworkError("\(path) is missing from the app bundle. Run `make build`.")
    }

    /// "Natural scrolling" of the Mac; on unless the user turned it off.
    private static var macScrollsNaturally: Bool {
        UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
    }

    private func programsBase64(_ name: String) throws -> String {
        Data(try resource("guest/programs/\(name)").utf8).base64EncodedString()
    }

    private func base64(_ name: String) throws -> String {
        Data(try guestResource(name).utf8).base64EncodedString()
    }

    private var hostName: String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let cleaned = String(instance.name.lowercased().map { allowed.contains($0) ? $0 : "-" })
        return "desktop-\(cleaned)"
    }

    private func hostSSHKeys() -> [String] {
        let ssh = fm.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        return ["id_ed25519.pub", "id_ecdsa.pub", "id_rsa.pub"].compactMap { name in
            (try? String(contentsOf: ssh.appendingPathComponent(name), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty && !$0.contains("\"") }
    }

    /// The password for the `ubuntu` user: the hash of the one the user chose, or one
    /// generated once and kept in clear text in a 0600 file.
    private func guestPassword() throws -> (value: String, isHash: Bool) {
        if let hash = try? String(contentsOf: instance.passwordHashURL, encoding: .utf8) {
            let trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("$6$"), !trimmed.contains("\"") { return (trimmed, true) }
        }
        if let existing = try? String(contentsOf: instance.passwordURL, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return (trimmed, false) }
        }
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        var generator = SystemRandomNumberGenerator()
        let password = String((0..<12).map { _ in alphabet.randomElement(using: &generator)! })
        fm.createFile(
            atPath: instance.passwordURL.path,
            contents: Data((password + "\n").utf8),
            attributes: [.posixPermissions: 0o600])
        return (password, false)
    }
}

// MARK: - Helpers

enum Tools {
    /// Finds an executable in PATH or the usual Homebrew and system locations.
    static func find(_ name: String, hint: String) throws -> String {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories =
            path.split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        for directory in directories {
            let candidate = "\(directory)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        throw TopworkError("Required tool '\(name)' was not found. \(hint)")
    }

    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            let name = (executable as NSString).lastPathComponent
            throw TopworkError(
                "\(name) \(arguments.first ?? "") failed (exit \(process.terminationStatus)): \(text)")
        }
        return text
    }
}

/// Downloads a file to a temporary location, reporting progress as a 0...1 fraction.
private final class Downloader: NSObject, URLSessionDownloadDelegate {
    private var continuation: CheckedContinuation<URL, Error>?
    private var progress: ((Double) -> Void)?
    private var lastPercent = -1

    func download(_ url: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        self.progress = progress
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let percent = Int(fraction * 100)
        if percent != lastPercent {
            lastPercent = percent
            progress?(fraction)
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            finish(.failure(TopworkError(
                "Download of \(downloadTask.originalRequest?.url?.absoluteString ?? "image") "
                    + "failed with HTTP \(http.statusCode)")))
            return
        }
        // The file at `location` is deleted when this method returns, so move it first.
        let kept = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloudimg-\(UUID().uuidString).img")
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            finish(.success(kept))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }

    private func finish(_ result: Result<URL, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}
