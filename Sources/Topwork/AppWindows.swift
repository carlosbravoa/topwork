import AppKit
import Carbon
import UserNotifications
import Compression
import CoreVideo
import IOSurface
import Virtualization

/// A Linux program shown in Mac windows, with no Linux desktop.
///
/// The guest runs Finestra's headless compositor, wdcomp, with the program as its only
/// client (see guest/programs/programs-runner.py). wdcomp's frame channel is a vsock connection to this
/// class: windows, titles and damaged rectangles of pixels come up, and pointer, keyboard,
/// size and focus go down. Each Linux window becomes an NSWindow. The message layouts are
/// those of Finestra's compositor/src/ipc.h: a 4-byte big-endian length, a type byte, and
/// fixed binary fields.
final class LinuxAppSession: NSObject {
    static let guestPort: UInt32 = 5003
    /// How this class reaches the app's GPU device.
    struct ResourceReader {
        /// The whole picture of a guest resource, read back into memory.
        let read: (_ resource: UInt32, _ alpha: Bool, _ completion: @escaping (CGImage?) -> Void) -> Void
        /// A rectangle of a guest resource copied into an IOSurface, on the GPU.
        let copy: (_ resource: UInt32, _ crop: CGRect, _ surface: IOSurface, _ completion: @escaping (Bool) -> Void) -> Void
    }
    /// `TOPWORK_APPS_READBACK=1` goes back to reading each frame into memory, to compare.
    private static let readsBack = ProcessInfo.processInfo.environment["TOPWORK_APPS_READBACK"] != nil

    private let instance: Instance
    private let connection: VZVirtioSocketConnection
    private let descriptor: Int32
    private var surfaces: [UInt32: LinuxSurface] = [:]
    /// Which window each subsurface is drawn in.
    private var subsurfaceWindow: [UInt32: UInt32] = [:]
    /// The pointer the program asked for.
    private(set) var cursor = NSCursor.arrow
    /// The clipboard of the Mac. `TOPWORK_PASTEBOARD=<name>` uses a named pasteboard, so
    /// that tests leave the real clipboard as it is.
    static let pasteboard = ProcessInfo.processInfo.environment["TOPWORK_PASTEBOARD"]
        .map { NSPasteboard(name: NSPasteboard.Name($0)) } ?? .general
    /// The Mac clipboard as last exchanged with the program, so nothing is sent twice.
    private var clipboardChange = -1
    private let writeQueue = DispatchQueue(label: "topwork.apps.write")
    var onEnd: (() -> Void)?
    /// The launcher app that stands for this program in the Dock (its process), or 0.
    var launcher: pid_t = 0

    /// The windows of the program without its menus and other popups.
    var topLevelSurfaces: [LinuxSurface] { surfaces.values.filter { !$0.isPopup }.sorted { $0.id < $1.id } }

    /// Brings the program's windows to the front; the one that had the keyboard last on top.
    func raise() {
        let windows = surfaces.values.map(\.window).filter { $0.canBecomeKey }
        for window in windows where window !== lastKey { window.orderFront(nil) }
        (lastKey ?? windows.first)?.makeKeyAndOrderFront(nil)
    }
    fileprivate(set) weak var lastKey: NSWindow?

    /// Asks the program to close its windows, as their close buttons would.
    func closeWindows() {
        for (id, surface) in surfaces where surface.window.canBecomeKey { send("K", u32: [id]) }
    }

    /// Runs when the program's first window is announced.
    var onFirstWindow: (() -> Void)?
    /// Runs when one of the program's windows takes the keyboard.
    var onActive: (() -> Void)?
    /// Reads a virtio-gpu resource of the guest; set when the app's own GPU device is in use.
    private let readResource: ResourceReader?
    // Counters for the log line, touched on the main thread only.
    private var frames = 0
    private var frameBytes = 0
    private var framePixels = 0
    private var lastReport = Date()
    private var lastAck: [UInt32: Date] = [:]
    /// `TOPWORK_APPS_FPS=0` removes the limit, for measurements.
    private static let frameInterval: TimeInterval = {
        let fps = Double(ProcessInfo.processInfo.environment["TOPWORK_APPS_FPS"] ?? "") ?? 60
        return fps > 0 ? 1 / fps : 0
    }()

    /// Connects to the guest and starts `command` there. `scale` is how many pixels the
    /// program draws per point.
    static func start(
        _ command: String, scale: Int, gpu: Bool = false, instance: Instance, vm: VZVirtualMachine,
        readResource: ResourceReader?, quiet: Bool = false,
        completion: @escaping (LinuxAppSession?) -> Void
    ) {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
            completion(nil)
            return
        }
        device.connect(toPort: guestPort) { result in
            guard case .success(let connection) = result else {
                if !quiet { log("Apps: nothing listens on vsock port \(guestPort) in the guest") }
                completion(nil)
                return
            }
            let session = LinuxAppSession(
                instance: instance, connection: connection, readResource: readResource)
            let verb = gpu && readResource != nil ? "rungpu" : "run"
            session.writeRaw(Data("\(verb) \(scale) \(command)\n".utf8))
            Thread.detachNewThread { session.readLoop() }
            log("Apps: started “\(command)”")
            completion(session)
        }
    }

    private init(
        instance: Instance, connection: VZVirtioSocketConnection, readResource: ResourceReader?
    ) {
        self.instance = instance
        self.connection = connection
        self.readResource = readResource
        descriptor = connection.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0, flags & O_NONBLOCK != 0 { _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) }
        super.init()
        // The layout chosen in the Mac's menu bar follows into the Linux windows.
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.keymapSource != nil else { return }
            self.offerKeymap()
        }
    }

    // MARK: Reading (own thread)

    private func readExactly(_ count: Int) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let got = data.withUnsafeMutableBytes {
                read(descriptor, $0.baseAddress! + offset, count - offset)
            }
            if got <= 0 { return nil }
            offset += got
        }
        return data
    }

    private func readLoop() {
        while let head = readExactly(4) {
            let length = Int(head.u32(0))
            guard length >= 1, length < 256 << 20, let message = readExactly(length) else { break }
            let type = message[message.startIndex]
            var payload = message.dropFirst()
            // Frames are unpacked here, off the main thread.
            if type == UInt8(ascii: "F"), payload.count >= 30 {
                let p = Data(payload)
                let width = Int(p.u32(12)), height = Int(p.u32(16))
                if p[28] & 1 != 0 {
                    guard let pixels = Self.inflate(p.dropFirst(30), size: width * height * 4) else {
                        log("Apps: a frame did not unpack")
                        continue
                    }
                    payload = p.prefix(30) + pixels
                }
            }
            let body = Data(payload)
            let wire = length
            DispatchQueue.main.async {
                if type == UInt8(ascii: "F") || type == UInt8(ascii: "M") { self.frameBytes += wire }
                self.handle(type, body)
            }
        }
        DispatchQueue.main.async { self.ended() }
    }

    /// wdcomp packs with zlib's `compress2`: a 2-byte header, raw deflate, a 4-byte checksum.
    private static func inflate(_ data: Data, size: Int) -> Data? {
        guard data.count > 6, size > 0 else { return nil }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { out in
            data.dropFirst(2).withUnsafeBytes { input in
                compression_decode_buffer(
                    out.bindMemory(to: UInt8.self).baseAddress!, size,
                    input.bindMemory(to: UInt8.self).baseAddress!, input.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        return written == size ? output : nil
    }

    // MARK: Messages from the compositor (main thread)

    /// Subsurfaces announced before the window they belong to, by that window's id, and
    /// the last picture of a surface that is not known yet. Firefox makes a menu's content
    /// surface first and the menu itself after it; without these the menu stayed empty.
    private var earlySubsurfaces: [UInt32: [Data]] = [:]
    private var earlyPictures: [UInt32: (type: UInt8, message: Data)] = [:]

    /// A window or subsurface has appeared: what arrived for it too early is applied now.
    private func applyEarly(for id: UInt32) {
        for message in earlySubsurfaces.removeValue(forKey: id) ?? [] {
            handle(UInt8(ascii: "S"), message)
        }
        if let picture = earlyPictures.removeValue(forKey: id) {
            handle(picture.type, picture.message)
        }
    }

    private func handle(_ type: UInt8, _ p: Data) {
        let kind = Character(UnicodeScalar(type))
        if kind == "F" || kind == "M", p.count >= 4 {
            let id = p.u32(0)
            if surfaces[id] == nil, subsurfaceWindow[id] == nil {
                // Kept for when the surface is announced, and answered, so that the
                // program goes on drawing.
                earlyPictures[id] = (type, p)
                acknowledge(id)
                return
            }
        }
        switch kind {
        case "W":
            guard p.count >= 20 else { return }
            let id = p.u32(0)
            let (title, _) = p.string(16)
            let surface = surfaces[id] ?? LinuxSurface(id: id, session: self, popupOf: nil, at: .zero)
            surfaces[id] = surface
            surface.window.title = title
            log("Apps: window \(id) “\(title)”")
            onFirstWindow?()
            onFirstWindow = nil
            applyEarly(for: id)
        case "U":
            guard p.count >= 24 else { return }
            let id = p.u32(0)
            let parent = surfaces[p.u32(4)]
            let origin = NSPoint(x: Int(Int32(bitPattern: p.u32(8))), y: Int(Int32(bitPattern: p.u32(12))))
            surfaces[id]?.close()
            surfaces[id] = LinuxSurface(id: id, session: self, popupOf: parent, at: origin)
            log("Apps: popup \(id) at \(Int(origin.x)),\(Int(origin.y))")
            applyEarly(for: id)
        case "T":
            guard p.count >= 6 else { return }
            surfaces[p.u32(0)]?.window.title = p.string(4).0
        case "X", "H":
            guard p.count >= 4 else { return }
            let id = p.u32(0)
            if let window = subsurfaceWindow[id] {
                surfaces[window]?.remove(subsurface: id)
                subsurfaceWindow[id] = nil
                return
            }
            earlySubsurfaces[id] = nil
            earlyPictures[id] = nil
            surfaces[id]?.close()
            surfaces[id] = nil
            subsurfaceWindow = subsurfaceWindow.filter { $0.value != id }
            log("Apps: window \(id) closed")
            endIfLeftWithoutWindows()
        case "S":
            // A surface inside a window: id, parent, x, y, z, whether it takes the pointer.
            guard p.count >= 21 else { return }
            let id = p.u32(0), parent = p.u32(4)
            var origin = NSPoint(x: Int(Int32(bitPattern: p.u32(8))), y: Int(Int32(bitPattern: p.u32(12))))
            var windowID = parent
            if let outer = subsurfaceWindow[parent], let sub = surfaces[outer]?.subsurfaces[parent] {
                // A subsurface of a subsurface is placed against its parent.
                windowID = outer
                origin.x += sub.origin.x
                origin.y += sub.origin.y
            }
            guard let surface = surfaces[windowID] else {
                // Its window has not been announced yet.
                earlySubsurfaces[parent, default: []].append(p)
                log("Apps: subsurface \(id) came before its window \(parent)")
                return
            }
            _ = surface.place(
                subsurface: id, at: origin, z: Int(Int32(bitPattern: p.u32(16))), takesInput: p[20] != 0)
            subsurfaceWindow[id] = windowID
            applyEarly(for: id)
        case "F":
            guard p.count >= 30 else { return }
            let id = p.u32(0)
            let scale = Int(max(1, p[29]))
            if let surface = surfaces[id] {
                surface.draw(
                    x: Int(p.u32(4)), y: Int(p.u32(8)), width: Int(p.u32(12)), height: Int(p.u32(16)),
                    fullWidth: Int(p.u32(20)), fullHeight: Int(p.u32(24)), scale: scale,
                    pixels: p.dropFirst(30))
            } else if let window = subsurfaceWindow[id], let surface = surfaces[window],
                let sub = surface.subsurfaces[id]
            {
                sub.picture.scale = scale
                if sub.picture.land(
                    x: Int(p.u32(4)), y: Int(p.u32(8)), width: Int(p.u32(12)), height: Int(p.u32(16)),
                    fullWidth: Int(p.u32(20)), fullHeight: Int(p.u32(24)), pixels: p.dropFirst(30))
                {
                    surface.shown(subsurface: sub)
                }
            }
            // Always answered: the program waits for it before it draws again.
            acknowledge(id)
            counted(pixels: Int(p.u32(12)) * Int(p.u32(16)))
        case "R":
            guard p.count >= 4 else { return }
            cursor = Self.cursor(shape: p.u32(0))
            for surface in surfaces.values {
                surface.window.invalidateCursorRects(for: surface.window.contentView!)
            }
        case "Y":
            // The program copied text: it becomes the Mac's clipboard.
            let text = String(decoding: p, as: UTF8.self)
            let pasteboard = Self.pasteboard
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            clipboardChange = pasteboard.changeCount
        case "M":
            // The window is in a GPU resource the host already has: read it there.
            guard p.count >= 34, let readResource else { return }
            let id = p.u32(0)
            let crop = CGRect(
                x: Int(p.u32(8)), y: Int(p.u32(12)), width: Int(p.u32(16)), height: Int(p.u32(20)))
            let scale = Int(max(1, p[32]))
            if ProcessInfo.processInfo.environment["TOPWORK_APPS_DEBUG"] != nil {
                log("Apps: window \(id) is resource \(p.u32(4)), \(crop) of \(p.u32(24))x\(p.u32(28)), scale \(scale)")
            }
            let picture = surfaces[id]?.picture
                ?? subsurfaceWindow[id].flatMap { surfaces[$0]?.subsurfaces[id]?.picture }
            if !Self.readsBack, let picture,
                let target = picture.nextSurface(width: Int(crop.width), height: Int(crop.height))
            {
                // The picture stays on the GPU: copied there into a surface the window shows.
                readResource.copy(p.u32(4), crop, target) { [weak self] copied in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if copied {
                            picture.scale = scale
                            picture.set(surface: target)
                            if let surface = self.surfaces[id] {
                                surface.pictureChanged()
                            } else if let window = self.subsurfaceWindow[id],
                                let surface = self.surfaces[window], let sub = surface.subsurfaces[id]
                            {
                                surface.shown(subsurface: sub)
                            }
                            self.counted(pixels: Int(crop.width * crop.height))
                        } else {
                            log("Apps: could not copy the GPU resource of window \(id)")
                        }
                        self.acknowledge(id)
                    }
                }
                return
            }
            readResource.read(p.u32(4), p[33] != 0) { [weak self] image in
                let cropped = image?.cropping(to: crop)
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let cropped, let surface = self.surfaces[id] {
                        surface.draw(image: cropped, scale: scale)
                        self.counted(pixels: cropped.width * cropped.height)
                    } else if let cropped, let window = self.subsurfaceWindow[id],
                        let surface = self.surfaces[window], let sub = surface.subsurfaces[id]
                    {
                        sub.picture.scale = scale
                        sub.picture.set(cropped)
                        surface.shown(subsurface: sub)
                        self.counted(pixels: cropped.width * cropped.height)
                    } else if cropped == nil {
                        log("Apps: could not read the GPU resource of window \(id)")
                    }
                    self.acknowledge(id)
                }
            }
        case "V":
            guard p.count >= 4, let surface = surfaces[p.u32(0)], let event = NSApp.currentEvent
            else { return }
            surface.window.performDrag(with: event)
        case "E":
            // The number of Wayland clients changed. One fewer while no window is left
            // means the program has gone; what remains are helpers the bus started.
            guard p.count >= 4 else { return }
            let count = Int(p.u32(0))
            if count < clients {
                clientLeft = Date()
                endIfLeftWithoutWindows()
            }
            clients = count
        case "L":
            log("Apps: wdcomp: \(String(decoding: p, as: UTF8.self))")
        default:
            break
        }
    }

    /// Tells the compositor a frame was shown, which lets the program draw the next one.
    /// Not sooner than a display frame after the last one: a program that draws as fast as
    /// it is allowed would otherwise keep a processor busy with frames nobody sees.
    private func acknowledge(_ id: UInt32) {
        let now = Date()
        let due = (lastAck[id] ?? .distantPast).addingTimeInterval(Self.frameInterval)
        if due <= now {
            lastAck[id] = now
            send("A", u32: [id])
        } else {
            lastAck[id] = due
            DispatchQueue.main.asyncAfter(deadline: .now() + due.timeIntervalSince(now)) { [weak self] in
                self?.send("A", u32: [id])
            }
        }
    }

    /// One line every two seconds while the program draws.
    private func counted(pixels: Int) {
        frames += 1
        framePixels += pixels
        let elapsed = Date().timeIntervalSince(lastReport)
        guard elapsed >= 2 else { return }
        log(
            String(
                format: "Apps: %.1f frames/s, %.1f megapixels/s, %.2f MB/s from the guest",
                Double(frames) / elapsed, Double(framePixels) / elapsed / 1e6,
                Double(frameBytes) / elapsed / 1e6))
        frames = 0
        framePixels = 0
        frameBytes = 0
        lastReport = Date()
    }

    /// A program whose last window closed is over, even when helpers it started through the
    /// session bus (portals, the accessibility bus) still hold a connection to the
    /// compositor and so keep it alive. A moment is left for a next window to appear:
    /// programs close one window and open another (a wizard, a splash screen).
    private func endIfLeftWithoutWindows() {
        // Not before its first window: helpers come and go while a program starts.
        guard surfaces.isEmpty, !isOver, onFirstWindow == nil else { return }
        // The program's own process has just left the compositor: it is over, at once.
        // Otherwise it may only be between two windows, and gets a moment.
        let left = Date().timeIntervalSince(clientLeft) < 3
        DispatchQueue.main.asyncAfter(deadline: .now() + (left ? 0.3 : 10)) { [weak self] in
            guard let self, self.surfaces.isEmpty, !self.isOver else { return }
            log("Apps: no window left; ending the program's session")
            // The reader sees the end of the connection and finishes the session.
            shutdown(self.descriptor, SHUT_RDWR)
        }
    }

    /// How many Wayland clients the compositor has, and when one last left.
    private var clients = 0
    private var clientLeft = Date.distantPast

    private var isOver = false

    private func ended() {
        guard !isOver else { return }
        isOver = true
        log("Apps: the program ended")
        for surface in surfaces.values { surface.close() }
        surfaces.removeAll()
        connection.close()
        onEnd?()
    }

    // MARK: Messages to the compositor

    private func writeRaw(_ data: Data) {
        let descriptor = descriptor
        writeQueue.async {
            data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let written = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                    if written <= 0 { return }
                    offset += written
                }
            }
        }
    }

    func send(_ type: Character, _ body: Data) {
        var message = Data()
        message.appendU32(UInt32(body.count + 1))
        message.append(type.asciiValue!)
        message.append(body)
        writeRaw(message)
    }

    func send(_ type: Character, u32 values: [UInt32]) {
        var body = Data()
        for value in values { body.appendU32(value) }
        send(type, body)
    }

    /// kind: 0 enter, 1 motion, 2 leave, 3 button, 4 axis.
    func sendPointer(_ id: UInt32, kind: UInt8, x: Int, y: Int, arg: UInt32 = 0, value: Int32 = 0) {
        var body = Data()
        body.appendU32(id)
        body.append(kind)
        body.appendU32(UInt32(bitPattern: Int32(x)))
        body.appendU32(UInt32(bitPattern: Int32(y)))
        body.appendU32(arg)
        body.appendU32(UInt32(bitPattern: value))
        send("P", body)
    }

    func sendKey(_ id: UInt32, evdev: UInt32, pressed: Bool) {
        var body = Data()
        body.appendU32(id)
        body.appendU32(evdev)
        body.append(pressed ? 1 : 0)
        send("D", body)
    }

    func sendFocus(_ id: UInt32, _ focused: Bool) {
        var body = Data()
        body.appendU32(id)
        body.append(focused ? 1 : 0)
        send("G", body)
    }

    /// The Mac layout the program's keymap was last made from.
    private var keymapSource: String?
    /// Whether the left Option key types characters too (see `MacKeymap`), instead of being Alt.
    private(set) var optionTypes = false

    /// Gives the programs the Mac's keyboard layout, if it changed since the last time.
    /// `TOPWORK_APPS_KEYMAP=0` leaves the guest's US layout.
    func offerKeymap(sourceID: String? = nil) {
        guard ProcessInfo.processInfo.environment["TOPWORK_APPS_KEYMAP"] != "0",
            let keymap = MacKeymap.make(sourceID: sourceID), keymap.name != keymapSource
        else { return }
        keymapSource = keymap.name
        optionTypes = keymap.optionTypesASCII
        log("Apps: keyboard layout \(keymap.name), left Option \(optionTypes ? "types" : "is Alt")")
        send("J", Data(keymap.text.utf8))
    }

    /// Gives the program the Mac's clipboard text, if it changed since the last exchange.
    func offerClipboard() {
        let pasteboard = Self.pasteboard
        guard pasteboard.changeCount != clipboardChange else { return }
        clipboardChange = pasteboard.changeCount
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        send("Y", Data(text.utf8))
    }

    /// A cursor-shape-v1 value as the nearest Mac cursor. 0 hides the pointer.
    private static func cursor(shape: UInt32) -> NSCursor {
        switch shape {
        case 0: return NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
        case 2: return .contextualMenu
        case 4: return .pointingHand
        case 8: return .crosshair
        case 9: return .iBeam
        case 10: return .iBeamCursorForVerticalLayout
        case 11: return .dragLink
        case 12: return .dragCopy
        case 14, 15: return .operationNotAllowed
        case 16: return .openHand
        case 13, 17, 32: return .closedHand
        case 18, 25, 26, 30: return .resizeLeftRight
        case 19, 22, 27, 31: return .resizeUpDown
        default: return .arrow
        }
    }

    // MARK: Tests without a screen

    /// Writes every window's picture to `app-<id>.png` in the instance directory.
    func dumpWindows() {
        for surface in surfaces.values {
            surface.writePNG(to: instance.directory.appendingPathComponent("app-\(surface.id).png"))
            surface.writeViewPNG(to: instance.directory.appendingPathComponent("app-\(surface.id)-view.png"))
        }
    }

    /// One scripted input line: `click <id> <x> <y>`, `key <id> <evdev code>`,
    /// `resize <id> <width> <height>`, `scroll <id> <x> <y> <pixels> <steps>`,
    /// `combo <id> <evdev codes…>`, `offer <id>` (the Mac clipboard), `layout <id> [input source]`,
    /// `close <id>`. Positions are in points.
    func script(_ words: [String]) {
        let numbers = words.dropFirst().compactMap { Int($0) }
        guard let first = numbers.first, let surface = surfaces[UInt32(first)] else {
            log("Apps: no such window in “\(words.joined(separator: " "))”")
            return
        }
        switch (words[0], numbers.count) {
        case ("click", 3):
            let x = numbers[1] * surface.scale, y = numbers[2] * surface.scale
            sendFocus(surface.id, true)
            sendPointer(surface.id, kind: 1, x: x, y: y)
            sendPointer(surface.id, kind: 3, x: x, y: y, arg: 0, value: 1)
            sendPointer(surface.id, kind: 3, x: x, y: y, arg: 0, value: 0)
        case ("key", 2):
            sendFocus(surface.id, true)
            sendKey(surface.id, evdev: UInt32(numbers[1]), pressed: true)
            sendKey(surface.id, evdev: UInt32(numbers[1]), pressed: false)
        case ("resize", 3):
            surface.window.setContentSize(NSSize(width: numbers[1], height: numbers[2]))
        case ("scroll", 5):
            // scroll <id> <x> <y> <pixels per step> <steps>, one step per display frame.
            let x = numbers[1] * surface.scale, y = numbers[2] * surface.scale
            sendPointer(surface.id, kind: 1, x: x, y: y)
            for step in 0..<numbers[4] {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) / 60) { [weak self] in
                    self?.sendPointer(
                        surface.id, kind: 4, x: x, y: y, arg: 0, value: Int32(numbers[3] * surface.scale))
                }
            }
        case ("offer", 1):
            offerClipboard()
        case ("focus", 1):
            // What a click on the window does to the Mac's own state.
            NSApp.activate(ignoringOtherApps: true)
            surface.window.makeKeyAndOrderFront(nil)
        case ("type", 2):
            // type <id> <Mac key code>: a key event through AppKit, as the keyboard sends it.
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(
                    with: kind, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: surface.window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                    isARepeat: false, keyCode: UInt16(numbers[1]))
                {
                    surface.window.sendEvent(event)
                }
            }
        case ("layout", 1):
            // layout <id> [input source id]: the Mac's layout, or another one, for tests.
            offerKeymap(sourceID: words.count > 2 ? words[2] : nil)
        case ("combo", 2...):
            // combo <id> <evdev code>…: all pressed in order, then released in reverse.
            sendFocus(surface.id, true)
            for code in numbers.dropFirst() { sendKey(surface.id, evdev: UInt32(code), pressed: true) }
            for code in numbers.dropFirst().reversed() { sendKey(surface.id, evdev: UInt32(code), pressed: false) }
        case ("close", 1):
            send("K", u32: [surface.id])
        default:
            log("Apps: not understood: \(words.joined(separator: " "))")
        }
    }
}

/// The pixels of one Linux surface: kept whole, updated by rectangles, or replaced by a
/// picture read from the GPU.
final class SurfacePicture {
    private var pixels = Data()
    private(set) var width = 0
    private(set) var height = 0
    private var gpuImage: CGImage?
    /// The picture as a surface on the GPU, when it came that way, and the few surfaces
    /// taken in turn: the one on screen must not be drawn into.
    private var gpuSurface: IOSurface?
    private var pool: [IOSurface] = []
    private var poolNext = 0
    var scale = 1

    /// What a layer shows.
    var contents: Any? { gpuSurface ?? image() }

    func nextSurface(width: Int, height: Int) -> IOSurface? {
        guard width > 0, height > 0 else { return nil }
        if pool.first?.width != width || pool.first?.height != height {
            pool = (0..<3).compactMap { _ in
                IOSurface(properties: [
                    .width: width, .height: height, .bytesPerElement: 4,
                    .pixelFormat: kCVPixelFormatType_32BGRA,
                ])
            }
            poolNext = 0
        }
        guard !pool.isEmpty else { return nil }
        poolNext = (poolNext + 1) % pool.count
        return pool[poolNext]
    }

    func set(surface: IOSurface) {
        gpuSurface = surface
        gpuImage = nil
        width = surface.width
        height = surface.height
    }

    var pointSize: NSSize { NSSize(width: width / scale, height: height / scale) }

    /// Lands a rectangle of RGBA pixels. False if it does not fit.
    func land(
        x: Int, y: Int, width: Int, height: Int, fullWidth: Int, fullHeight: Int, pixels rectangle: Data
    ) -> Bool {
        guard fullWidth > 0, fullHeight > 0, rectangle.count >= width * height * 4,
            x + width <= fullWidth, y + height <= fullHeight
        else { return false }
        if fullWidth != self.width || fullHeight != self.height || gpuImage != nil || gpuSurface != nil {
            pixels = Data(count: fullWidth * fullHeight * 4)
            self.width = fullWidth
            self.height = fullHeight
            gpuImage = nil
            gpuSurface = nil
        }
        pixels.withUnsafeMutableBytes { target in
            rectangle.withUnsafeBytes { source in
                for row in 0..<height {
                    memcpy(
                        target.baseAddress! + ((y + row) * fullWidth + x) * 4,
                        source.baseAddress! + row * width * 4, width * 4)
                }
            }
        }
        return true
    }

    func set(_ image: CGImage) {
        gpuSurface = nil
        gpuImage = image
        width = image.width
        height = image.height
    }

    func image() -> CGImage? {
        if let gpuImage { return gpuImage }
        if let gpuSurface {
            // A copy in memory, for the test dumps only.
            gpuSurface.lock(options: .readOnly, seed: nil)
            defer { gpuSurface.unlock(options: .readOnly, seed: nil) }
            let data = Data(bytes: gpuSurface.baseAddress, count: gpuSurface.bytesPerRow * height)
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: gpuSurface.bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                        | CGImageAlphaInfo.premultipliedFirst.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        guard width > 0, let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// A surface drawn inside a window at a fixed place: a video, or the page of a browser.
final class LinuxSubsurface {
    let id: UInt32
    let picture = SurfacePicture()
    let layer = CALayer()
    /// Top-left corner in the window, in points.
    var origin = NSPoint.zero
    var z = 0
    var takesInput = true

    init(id: UInt32) {
        self.id = id
        layer.contentsGravity = .resize
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    }

    var frame: NSRect { NSRect(origin: origin, size: picture.pointSize) }
}

/// One Linux window or popup, and the Mac window that shows it.
final class LinuxSurface: NSObject, NSWindowDelegate {
    let id: UInt32
    let window: NSWindow
    let picture = SurfacePicture()
    var scale: Int { picture.scale }
    private(set) var subsurfaces: [UInt32: LinuxSubsurface] = [:]
    private weak var session: LinuxAppSession?
    private let view: LinuxSurfaceView
    let isPopup: Bool

    /// The content of the window as a PNG file; the size in pixels, or nil.
    func savePicture(to url: URL) -> (width: Int, height: Int)? {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]),
            (try? data.write(to: url, options: .atomic)) != nil
        else { return nil }
        return (bitmap.pixelsWide, bitmap.pixelsHigh)
    }
    /// The size the program last drew at, in points; a resize to it is not sent back.
    private var drawnSize = NSSize.zero
    /// The frame of the window when the user began to drag an edge.
    private var liveResizeStart: NSRect?
    private var shown = false

    init(id: UInt32, session: LinuxAppSession, popupOf parent: LinuxSurface?, at origin: NSPoint) {
        self.id = id
        self.session = session
        isPopup = parent != nil
        // GNOME programs draw their own title bar, so the Mac's is left empty and transparent
        // and the program's shows through. The window keeps the Mac's shadow, corners and edges.
        let style: NSWindow.StyleMask =
            isPopup ? [.borderless] : [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window = LinuxWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: style,
            backing: .buffered, defer: false)
        view = LinuxSurfaceView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        super.init()
        window.isReleasedWhenClosed = false
        window.contentView = view
        // The program draws rounded corners and leaves the rest of its rectangle clear.
        window.isOpaque = false
        window.backgroundColor = .clear
        view.surface = self
        view.session = session
        if isPopup {
            window.hasShadow = true
            window.level = .popUpMenu
            if let parent {
                // Popup positions are relative to the parent's top-left corner, y downward.
                let frame = parent.window.frame
                window.setFrameTopLeftPoint(NSPoint(x: frame.minX + origin.x, y: frame.maxY - origin.y))
                parent.window.addChildWindow(window, ordered: .above)
            }
        } else {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = true
            }
            window.delegate = self
            window.acceptsMouseMovedEvents = true
            window.center()
        }
    }

    func close() {
        window.parent?.removeChildWindow(window)
        window.delegate = nil
        window.orderOut(nil)
    }

    /// The whole content area, title bar strip included: the program draws under it.
    private var contentSize: NSSize { view.frame.size }

    /// Lands a rectangle of RGBA pixels on the window's picture and shows it.
    func draw(
        x: Int, y: Int, width: Int, height: Int, fullWidth: Int, fullHeight: Int, scale: Int,
        pixels rectangle: Data
    ) {
        picture.scale = scale
        guard picture.land(
            x: x, y: y, width: width, height: height, fullWidth: fullWidth, fullHeight: fullHeight,
            pixels: rectangle)
        else { return }
        show()
    }

    /// Shows a whole picture that came from the GPU.
    func draw(image: CGImage, scale: Int) {
        picture.scale = scale
        picture.set(image)
        show()
    }

    /// The picture was replaced from outside (a GPU surface).
    func pictureChanged() { show() }

    private func show() {
        view.contentLayer.contents = picture.contents
        let size = picture.pointSize
        if size != drawnSize {
            drawnSize = size
            // While the user drags an edge, the Mac window has the size of the pointer and
            // the frames of the program follow it. Giving the window the size of a frame
            // that is behind moved the edges that are not dragged.
            if contentSize != size, !window.inLiveResize { fit(to: size) }
            view.arrange()
        }
        if !shown {
            shown = true
            if isPopup {
                window.orderFront(nil)
            } else {
                // The program was just asked for: it comes to the front and takes the keyboard.
                // Only this window: the other programs' windows stay where they are.
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(view)
                LinuxApps.activateKeyWindowOnly()
            }
        }
        // The Mac's shadow follows the picture's outline, which changes with it.
        if isPopup { window.invalidateShadow() }
    }

    // MARK: Subsurfaces

    func place(subsurface id: UInt32, at origin: NSPoint, z: Int, takesInput: Bool) -> LinuxSubsurface {
        let sub = subsurfaces[id] ?? LinuxSubsurface(id: id)
        if subsurfaces[id] == nil {
            subsurfaces[id] = sub
            view.layer?.addSublayer(sub.layer)
        }
        sub.origin = origin
        sub.z = z
        sub.takesInput = takesInput
        view.arrange()
        return sub
    }

    func remove(subsurface id: UInt32) {
        subsurfaces[id]?.layer.removeFromSuperlayer()
        subsurfaces[id] = nil
    }

    func shown(subsurface sub: LinuxSubsurface) {
        sub.layer.contents = sub.picture.contents
        view.arrange()
    }

    /// The subsurface that takes the pointer at a point of the window, topmost first.
    func subsurface(at point: NSPoint) -> LinuxSubsurface? {
        subsurfaces.values
            .filter { $0.takesInput && $0.z > 0 && $0.frame.contains(point) }
            .max { $0.z < $1.z }
    }

    func writePNG(to url: URL) {
        // What the window shows: its own picture with the subsurfaces over and under it.
        let size = picture.pointSize
        guard size.width > 0, size.height > 0,
            let context = CGContext(
                data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8,
                bytesPerRow: picture.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        let scale = CGFloat(picture.scale)
        func paint(_ image: CGImage?, _ frame: NSRect) {
            guard let image else { return }
            // Core Graphics has its origin at the bottom left.
            context.draw(
                image,
                in: CGRect(
                    x: frame.minX * scale, y: (size.height - frame.maxY) * scale,
                    width: frame.width * scale, height: frame.height * scale))
        }
        let subs = subsurfaces.values.sorted { $0.z < $1.z }
        for sub in subs where sub.z < 0 { paint(sub.picture.image(), sub.frame) }
        paint(picture.image(), NSRect(origin: .zero, size: size))
        for sub in subs where sub.z >= 0 { paint(sub.picture.image(), sub.frame) }
        guard let image = context.makeImage() else { return }
        let bitmap = NSBitmapImageRep(cgImage: image)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// The view as AppKit draws it, layers and all: a check of the layout without a screen.
    func writeViewPNG(to url: URL) {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    // MARK: NSWindowDelegate

    /// Gives the window the size of the program's frame. The corner opposite to the edges
    /// that a resize moved stays in place; without a resize, the top-left corner.
    private func fit(to size: NSSize) {
        let before = window.frame
        let movedLeft = liveResizeStart.map { abs($0.minX - before.minX) > 0.5 } ?? false
        let movedBottom = liveResizeStart.map { abs($0.minY - before.minY) > 0.5 } ?? true
        window.setContentSize(size)
        guard !isPopup || shown else { return }
        var origin = window.frame.origin
        origin.x = movedLeft ? before.maxX - window.frame.width : before.minX
        origin.y = movedBottom ? before.maxY - window.frame.height : before.minY
        window.setFrameOrigin(origin)
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        liveResizeStart = window.frame
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        // The program may answer with another size than asked for (its smallest size, a
        // grid of characters). Its last frame is waited for, then the window takes its size.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.window.inLiveResize else { return }
            if self.contentSize != self.drawnSize, self.drawnSize.width >= 1 { self.fit(to: self.drawnSize) }
            self.liveResizeStart = nil
            self.view.arrange()
        }
    }

    func windowDidResize(_ notification: Notification) {
        let size = contentSize
        view.arrange()
        guard size != drawnSize, size.width >= 1, size.height >= 1 else { return }
        log("Apps: window \(id) resized to \(Int(size.width))x\(Int(size.height)) points")
        session?.send("C", u32: [id, UInt32(size.width), UInt32(size.height)])
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // The program decides: it may ask about unsaved work first.
        session?.send("K", u32: [id])
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        session?.lastKey = window
        session?.onActive?()
        session?.offerKeymap()
        session?.offerClipboard()
        session?.sendFocus(id, true)
    }

    func windowDidResignKey(_ notification: Notification) { session?.sendFocus(id, false) }
}

/// Without a title bar a window refuses the keyboard unless it says otherwise.
private final class LinuxWindow: NSWindow {
    // Not `contains(.borderless)`: that style is the empty set, which every set contains.
    override var canBecomeKey: Bool { styleMask.contains(.titled) }
    override var canBecomeMain: Bool { styleMask.contains(.titled) }
}

/// Shows the picture and turns Mac events into the compositor's.
final class LinuxSurfaceView: NSView {
    weak var surface: LinuxSurface?
    weak var session: LinuxAppSession?
    /// The window's own picture. Subsurfaces are its siblings, above or below.
    let contentLayer = CALayer()
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.isOpaque = false
        contentLayer.contentsGravity = .resize
        contentLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(contentLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The program moves its window by its own title bar (it asks with a message).
    override var mouseDownCanMoveWindow: Bool { false }

    /// Puts every layer where its surface is, at the size the program drew it. During a
    /// resize the picture keeps its size and its top-left corner until the program redraws.
    func arrange() {
        guard let surface, let layer else { return }
        // A frame given with y downward, in whichever direction this layer counts.
        func place(_ sublayer: CALayer, _ frame: NSRect, z: Int) {
            let y = layer.contentsAreFlipped() ? frame.minY : bounds.height - frame.maxY
            sublayer.frame = CGRect(x: frame.minX, y: y, width: frame.width, height: frame.height)
            sublayer.zPosition = CGFloat(z)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place(contentLayer, NSRect(origin: .zero, size: surface.picture.pointSize), z: 0)
        for sub in surface.subsurfaces.values { place(sub.layer, sub.frame, z: sub.z) }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        arrange()
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: session?.cursor ?? .arrow)
    }

    private func pointer(_ event: NSEvent, kind: UInt8, arg: UInt32 = 0, value: Int32 = 0) {
        guard let surface, let session else { return }
        let point = convert(event.locationInWindow, from: nil)
        // The surface under the pointer gets the event, in its own pixels.
        if kind != 2, let sub = surface.subsurface(at: point) {
            session.sendPointer(
                sub.id, kind: kind, x: Int(point.x - sub.origin.x) * sub.picture.scale,
                y: Int(point.y - sub.origin.y) * sub.picture.scale, arg: arg, value: value)
            return
        }
        session.sendPointer(
            surface.id, kind: kind, x: Int(point.x) * surface.scale, y: Int(point.y) * surface.scale,
            arg: arg, value: value)
    }

    override func mouseEntered(with event: NSEvent) { pointer(event, kind: 0) }
    override func mouseExited(with event: NSEvent) { pointer(event, kind: 2) }
    override func mouseMoved(with event: NSEvent) { pointer(event, kind: 1) }
    override func mouseDragged(with event: NSEvent) { pointer(event, kind: 1) }
    override func rightMouseDragged(with event: NSEvent) { pointer(event, kind: 1) }
    override func otherMouseDragged(with event: NSEvent) { pointer(event, kind: 1) }
    override func mouseDown(with event: NSEvent) {
        // A click also gives the window the keyboard, should it not have it yet.
        if let window, !window.isKeyWindow, window.canBecomeKey { window.makeKey() }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        pointer(event, kind: 3, arg: 0, value: 1)
    }
    override func mouseUp(with event: NSEvent) { pointer(event, kind: 3, arg: 0, value: 0) }
    override func rightMouseDown(with event: NSEvent) { pointer(event, kind: 3, arg: 2, value: 1) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, kind: 3, arg: 2, value: 0) }
    override func otherMouseDown(with event: NSEvent) { pointer(event, kind: 3, arg: 1, value: 1) }
    override func otherMouseUp(with event: NSEvent) { pointer(event, kind: 3, arg: 1, value: 0) }

    override func scrollWheel(with event: NSEvent) {
        let scale = Int32(surface?.scale ?? 1)
        // Axis 0 is vertical and 1 horizontal; positive is down and right.
        if event.scrollingDeltaY != 0 {
            pointer(event, kind: 4, arg: 0, value: Int32(-event.scrollingDeltaY) * scale)
        }
        if event.scrollingDeltaX != 0 {
            pointer(event, kind: 4, arg: 1, value: Int32(-event.scrollingDeltaX) * scale)
        }
    }

    override func keyDown(with event: NSEvent) { key(event, pressed: true) }
    override func keyUp(with event: NSEvent) { key(event, pressed: false) }

    private func key(_ event: NSEvent, pressed: Bool) {
        guard let surface, let code = Self.evdev[event.keyCode] else { return }
        session?.sendKey(surface.id, evdev: code, pressed: pressed)
    }

    /// Command with a key belongs to the Linux program (as Ctrl, see the table), not to this
    /// app's menu: Command-Q must close a document there, not shut the virtual machine down.
    /// The Mac does not report the release of a key while Command is held, so both are sent.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.contains(.command),
            window?.isKeyWindow == true, let surface, let code = Self.evdev[event.keyCode]
        else { return super.performKeyEquivalent(with: event) }
        session?.sendKey(surface.id, evdev: code, pressed: true)
        session?.sendKey(surface.id, evdev: code, pressed: false)
        return true
    }

    /// Modifier keys arrive as changes of the flags, not as key events.
    override func flagsChanged(with event: NSEvent) {
        guard let surface, var code = Self.evdev[event.keyCode] else { return }
        // Caps Lock arrives as one change per press; Linux wants a press and a release.
        if event.keyCode == 57 {
            session?.sendKey(surface.id, evdev: code, pressed: true)
            session?.sendKey(surface.id, evdev: code, pressed: false)
            return
        }
        // Right Option is AltGr (types the layout's Option characters). Left Option is Alt,
        // unless the layout needs Option for plain ASCII; then it types as well.
        if event.keyCode == 58, session?.optionTypes == true { code = 100 }
        let flag: NSEvent.ModifierFlags
        switch event.keyCode {
        case 56, 60: flag = .shift
        case 59, 62: flag = .control
        case 58, 61: flag = .option
        case 55, 54: flag = .command
        default: return
        }
        session?.sendKey(surface.id, evdev: code, pressed: event.modifierFlags.contains(flag))
    }

    /// Mac virtual key codes to Linux evdev key codes, for an ANSI keyboard. Command is sent
    /// as Ctrl, so the shortcuts a Mac user's hands know (copy, paste, save) do what they
    /// expect in a Linux program.
    private static let evdev: [UInt16: UInt32] = [
        0: 30, 11: 48, 8: 46, 2: 32, 14: 18, 3: 33, 5: 34, 4: 35, 34: 23, 38: 36, 40: 37, 37: 38,
        46: 50, 45: 49, 31: 24, 35: 25, 12: 16, 15: 19, 1: 31, 17: 20, 32: 22, 9: 47, 13: 17,
        7: 45, 16: 21, 6: 44,
        18: 2, 19: 3, 20: 4, 21: 5, 23: 6, 22: 7, 26: 8, 28: 9, 25: 10, 29: 11,
        27: 12, 24: 13, 33: 26, 30: 27, 42: 43, 41: 39, 39: 40, 50: 41, 43: 51, 47: 52, 44: 53,
        36: 28, 48: 15, 49: 57, 51: 14, 53: 1, 117: 111, 10: 86,
        123: 105, 124: 106, 125: 108, 126: 103, 115: 102, 119: 107, 116: 104, 121: 109,
        122: 59, 120: 60, 99: 61, 118: 62, 96: 63, 97: 64, 98: 65, 100: 66, 101: 67, 109: 68,
        103: 87, 111: 88,
        56: 42, 60: 54, 59: 29, 62: 97, 58: 56, 61: 100, 55: 29, 54: 97, 57: 58,
    ]
}

extension Data {
    fileprivate func u32(_ offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }

    /// A string with a 2-byte length in front. Returns it and the offset after it.
    fileprivate func string(_ offset: Int) -> (String, Int) {
        guard count >= offset + 2 else { return ("", offset) }
        let i = startIndex + offset
        let length = Int(self[i]) << 8 | Int(self[i + 1])
        guard count >= offset + 2 + length else { return ("", offset + 2) }
        return (String(decoding: self[(i + 2)..<(i + 2 + length)], as: UTF8.self), offset + 2 + length)
    }

    fileprivate mutating func appendU32(_ value: UInt32) {
        append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)])
    }
}

/// Takes requests from `--apps`, in another process, through a file in the instance
/// directory, one per line: `run <scale> <command>`, `dump`, or a line for
/// `LinuxAppSession.script`.
final class LinuxApps {
    private let instance: Instance
    private let vm: VZVirtualMachine
    private let readResource: LinuxAppSession.ResourceReader?
    private var sessions: [LinuxAppSession] = []
    private var watcher: DispatchSourceFileSystemObject?
    /// The manager asked for the desktop's window of a machine started for its programs.
    var onShowDesktop: (() -> Void)?
    /// …or for it to be put away, the machine going on for its programs.
    var onHideDesktop: (() -> Void)?
    var onUSB: (([String]) -> Void)?
    /// Test aid: `pointer <x> <y>` moves the pointer of the desktop window; fractions of the view.
    var onPointerTest: ((Double, Double) -> Void)?
    var onClickTest: ((Double, Double) -> Void)?
    var onDesktopSize: ((Double, Double) -> Void)?

    init(instance: Instance, vm: VZVirtualMachine, readResource: LinuxAppSession.ResourceReader?) {
        self.instance = instance
        self.vm = vm
        self.readResource = readResource
    }

    static func requestURL(_ instance: Instance) -> URL {
        instance.directory.appendingPathComponent("apps-request")
    }

    /// Requests from other processes (the manager, the launchers, `--apps`): one file each
    /// in this folder, so that two written at the same moment are both taken.
    static func requestsURL(_ instance: Instance) -> URL {
        instance.directory.appendingPathComponent("apps-requests", isDirectory: true)
    }

    static func post(_ request: String, to instance: Instance) throws {
        let directory = requestsURL(instance)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = String(format: "%.6f-%d-%@", Date().timeIntervalSince1970, getpid(), UUID().uuidString)
        // Written under a hidden name and then renamed. The system's own atomic write puts
        // its temporary file in the same folder under a visible name, and the reader took
        // that one and then the final one: every request twice.
        let hidden = directory.appendingPathComponent("." + name)
        try request.write(to: hidden, atomically: false, encoding: .utf8)
        try FileManager.default.moveItem(at: hidden, to: directory.appendingPathComponent(name))
    }

    private var requestsWatcher: DispatchSourceFileSystemObject?

    // MARK: Requests with an answer (command line, MCP server)

    static func answerURL(_ instance: Instance, id: String) -> URL {
        instance.directory.appendingPathComponent("agent-answers", isDirectory: true)
            .appendingPathComponent(id + ".json")
    }

    /// A picture of the desktop view, written to a file; set by the owner of the window.
    var onDesktopPicture: ((URL) -> Bool)?

    private func answerAgent(id: String, verb: String, payload: String) {
        guard id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return }
        let url = Self.answerURL(instance, id: id)
        func answer(_ data: Data) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        func answer(_ object: [String: Any]) {
            answer((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8))
        }
        let body = Data(base64Encoded: payload) ?? Data()
        let asked = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        switch verb {
        case "exec":
            // Passed on to the runner in Ubuntu, which answers with JSON.
            // A runner from before this request answers nothing. Right after the start the
            // app support may still be in its update, so the request is repeated for a while.
            func attempt(_ left: Int) {
                ask("exec \(body.count)", body: body, patience: 20) { data in
                    if let data, !data.isEmpty {
                        answer(data)
                    } else if left > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { attempt(left - 1) }
                    } else {
                        answer(["error": "Ubuntu did not answer. App support may be missing or out of date."])
                    }
                }
            }
            attempt(10)
        case "windows":
            answer(["windows": agentWindows().map { $0.description }])
        case "screenshot":
            guard let path = asked["path"] as? String else { return answer(["error": "no path"]) }
            let file = URL(fileURLWithPath: path)
            if let number = asked["window"] as? Int {
                guard let surface = sessions.flatMap(\.topLevelSurfaces).first(where: { $0.window.windowNumber == number })
                else { return answer(["error": "no Linux window with the id \(number)"]) }
                guard let size = surface.savePicture(to: file) else { return answer(["error": "the picture could not be written"]) }
                answer(["path": path, "width": size.width, "height": size.height, "title": surface.window.title])
            } else {
                guard onDesktopPicture?(file) == true else {
                    return answer(["error": "the desktop window is not shown; switch to Full-desktop mode or name a window"])
                }
                answer(["path": path])
            }
        default:
            answer(["error": "unknown request \(verb)"])
        }
    }

    private func agentWindows() -> [(description: [String: Any], surface: LinuxSurface)] {
        sessions.flatMap(\.topLevelSurfaces).filter { $0.window.isVisible }.map { surface in
            let size = surface.window.contentView?.bounds.size ?? .zero
            return ([
                "id": surface.window.windowNumber, "title": surface.window.title,
                "width": Int(size.width), "height": Int(size.height),
            ], surface)
        }
    }

    private func takePostedRequests() {
        let directory = Self.requestsURL(instance)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        for name in names where !name.hasPrefix(".") {
            let url = directory.appendingPathComponent(name)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            try? FileManager.default.removeItem(at: url)
            // One left from a time this machine was not running is not acted on late.
            if let date, date.timeIntervalSinceNow < -60 { continue }
            for line in text.split(separator: "\n") { handle(request: String(line)) }
        }
    }

    func watchRequests() {
        let requests = Self.requestsURL(instance)
        try? FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        let requestsDescriptor = open(requests.path, O_EVTONLY)
        if requestsDescriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: requestsDescriptor, eventMask: .write, queue: .main)
            source.setEventHandler { [weak self] in self?.takePostedRequests() }
            source.setCancelHandler { close(requestsDescriptor) }
            source.resume()
            requestsWatcher = source
            takePostedRequests()
        }
        let descriptor = open(instance.directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.takeRequest() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watcher = source
        // A request written just before this virtual machine started (a program opened
        // while it was stopped) is taken now; an old one is left over and dropped.
        let url = Self.requestURL(instance)
        if let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date {
            if date.timeIntervalSinceNow > -60 { takeRequest() } else { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Where the manager and the launchers find the programs of a virtual machine: a list
    /// (`programs.tsv`: name, command, icon file) and the icons as PNG.
    static func cacheURL(_ instance: Instance) -> URL {
        instance.directory.appendingPathComponent("apps", isDirectory: true)
    }

    /// One request to the guest's runner and its whole answer. Tried again while the guest
    /// is still starting, for up to `patience` seconds.
    private func ask(
        _ request: String, body: Data? = nil, patience: TimeInterval = 0, completion: @escaping (Data?) -> Void
    ) {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { return completion(nil) }
        let deadline = Date().addingTimeInterval(patience)
        func attempt() {
            device.connect(toPort: LinuxAppSession.guestPort) { result in
                guard case .success(let connection) = result else {
                    if Date() < deadline {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { attempt() }
                    } else {
                        completion(nil)
                    }
                    return
                }
                let descriptor = connection.fileDescriptor
                Thread.detachNewThread {
                    var message = Data("\(request)\n".utf8)
                    if let body { message.append(body) }
                    var sent = 0
                    while sent < message.count {
                        let wrote = message.withUnsafeBytes {
                            write(descriptor, $0.baseAddress! + sent, message.count - sent)
                        }
                        if wrote <= 0 { break }
                        sent += wrote
                    }
                    var answer = Data()
                    var buffer = [UInt8](repeating: 0, count: 65536)
                    while true {
                        let got = read(descriptor, &buffer, buffer.count)
                        if got <= 0 { break }
                        answer.append(contentsOf: buffer[0..<got])
                    }
                    DispatchQueue.main.async {
                        connection.close()
                        completion(answer)
                    }
                }
            }
        }
        attempt()
    }

    /// Compares the program support installed in the guest with the files of this app and
    /// replaces it when they differ. Called once, when the virtual machine has started. A
    /// runner from before this request existed answers nothing and is left as it is.
    func updateProgramSupport(patience: TimeInterval, secondAttempt: Bool = false) {
        guard let wanted = ProgramSupport.version else { return }
        ask("version", patience: patience) { [weak self] answer in
            guard let self, let answer, let installed = String(data: answer, encoding: .utf8),
                installed.count == 64, installed != wanted
            else { return }
            guard !self.hasPrograms, let archive = ProgramSupport.archive() else { return }
            log("Apps: program support in the guest differs from this app's, updating")
            self.ask("update \(archive.count)", body: archive) { [weak self] answer in
                let text = answer.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if text == "busy" || text.hasPrefix("error") {
                    log("Apps: program support not updated (\(text))")
                    return
                }
                // The installer restarts the runner, which may cut the answer short. What
                // counts is the version the new runner reports.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    self?.ask("version", patience: 60) { answer in
                        let now = answer.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        if now == wanted {
                            log("Apps: program support updated")
                        } else if !secondAttempt, now.count == 64 {
                            // A runner takes only the files it knows of. The one just
                            // installed knows them all, so a second update completes it.
                            self?.updateProgramSupport(patience: 30, secondAttempt: true)
                            return
                        } else {
                            log("Apps: program support not updated (the guest reports another version)")
                        }
                        self?.refreshPrograms(patience: 30)
                    }
                }
            }
        }
    }

    /// Gives Ubuntu the time zone of the Mac: the clocks agree in UTC, and a new virtual
    /// machine has the zone UTC. Sent when the list of programs is fetched and when the
    /// zone of the Mac changes.
    func sendTimeZone() {
        if zoneObserver == nil {
            zoneObserver = NotificationCenter.default.addObserver(
                forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
            ) { [weak self] _ in self?.sendTimeZone() }
        }
        let zone = TimeZone.current.identifier
        guard zone != sentZone else { return }
        ask("zone \(zone)") { [weak self] answer in
            let text = answer.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            guard text.hasPrefix("zone set") || text.hasPrefix("zone same") else {
                if !text.isEmpty { log("Apps: time zone \(zone) not set in Ubuntu (\(text))") }
                return
            }
            self?.sentZone = zone
            if text.hasPrefix("zone set") { log("Apps: time zone of Ubuntu set to \(zone)") }
        }
    }
    private var sentZone: String?
    private var zoneObserver: NSObjectProtocol?

    /// Fetches the list of programs and their icons from the guest into the cache.
    func refreshPrograms(patience: TimeInterval = 0) {
        let directory = Self.cacheURL(instance)
        ask("list", patience: patience) { [weak self] answer in
            guard let self, let answer, !answer.isEmpty,
                let text = String(data: answer, encoding: .utf8)
            else { return }
            try? "".write(to: self.instance.readyURL, atomically: true, encoding: .utf8)
            self.sendTimeZone()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var lines: [String] = []
            var icons: [(name: String, file: String)] = []
            for line in text.split(separator: "\n") {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard fields.count >= 2 else { continue }
                let icon = fields.count > 2 ? fields[2] : ""
                // The icon's file is named after the program; anything odd in the name is dropped.
                let file = fields[0].unicodeScalars.map {
                    CharacterSet.alphanumerics.contains($0) ? String($0) : "-"
                }.joined() + ".png"
                let types = fields.count > 3 ? fields[3] : ""
                lines.append("\(fields[0])\t\(fields[1])\t\(icon.isEmpty ? "" : file)\t\(types)")
                if !icon.isEmpty { icons.append((icon, file)) }
            }
            // One icon at a time: the runner takes few connections at once.
            func next(_ index: Int) {
                guard index < icons.count else {
                    try? lines.sorted().joined(separator: "\n").write(
                        to: directory.appendingPathComponent("programs.tsv"), atomically: true, encoding: .utf8)
                    log("Apps: \(lines.count) programs listed")
                    let instance = self.instance
                    DispatchQueue.global(qos: .utility).async { ProgramStore.setOpenWith(instance, on: true) }
                    return
                }
                self.ask("icon \(icons[index].name)") { data in
                    if let data, !data.isEmpty {
                        try? data.write(to: directory.appendingPathComponent(icons[index].file), options: .atomic)
                    }
                    next(index + 1)
                }
            }
            next(0)
        }
    }

    /// Opens a program the way the manager and the launchers ask for it: on the GPU, at the
    /// screen's scale, waiting for a guest that is still starting.
    /// Opens files of the Mac with a program. A file in a shared folder is opened where it
    /// is, so what the program saves is saved on the Mac. Any other file is copied to
    /// ~/Topwork in the guest and the copy is opened.
    private func openProgram(_ command: String, files: [String], launcher: pid_t = 0) {
        var paths: [String] = []
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        func next(_ index: Int) {
            guard index < files.count else {
                openProgram(([command] + paths.map(quoted)).joined(separator: " "), launcher: launcher)
                return
            }
            let url = URL(fileURLWithPath: files[index])
            if let path = VMConfig.guestPath(for: url, instance: instance) {
                paths.append(path)
                return next(index + 1)
            }
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue,
                let data = try? Data(contentsOf: url)
            else {
                log("Apps: “\(url.path)” is not in a shared folder and cannot be copied")
                return next(index + 1)
            }
            ask("put \(data.count) \(url.lastPathComponent)", body: data, patience: 180) { answer in
                if let answer, let path = String(data: answer, encoding: .utf8), !path.isEmpty {
                    log("Apps: “\(url.lastPathComponent)” copied to \(path) in Ubuntu")
                    paths.append(path)
                } else {
                    log("Apps: “\(url.lastPathComponent)” could not be copied to Ubuntu")
                }
                next(index + 1)
            }
        }
        next(0)
    }

    /// Whether notifications that the desktop session received go to the Mac. Not while
    /// the desktop's own window shows them.
    var showsNotifications: () -> Bool = { true }

    /// Keeps a connection to the guest's runner on which it writes notifications, one JSON
    /// line each, and shows them as Mac notifications.
    func listenForEvents() {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { return }
        device.connect(toPort: LinuxAppSession.guestPort) { [weak self] result in
            guard let self else { return }
            guard case .success(let connection) = result else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.listenForEvents() }
                return
            }
            let descriptor = connection.fileDescriptor
            Thread.detachNewThread { [weak self] in
                _ = "events\n".withCString { write(descriptor, $0, 7) }
                var pending = Data()
                var buffer = [UInt8](repeating: 0, count: 65536)
                while true {
                    let got = read(descriptor, &buffer, buffer.count)
                    if got <= 0 { break }
                    pending.append(contentsOf: buffer[0..<got])
                    while let end = pending.firstIndex(of: 10) {
                        let line = pending[pending.startIndex..<end]
                        pending = pending[(end + 1)...]
                        if let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                            DispatchQueue.main.async { self?.take(event: event) }
                        }
                    }
                }
                DispatchQueue.main.async {
                    connection.close()
                    // Requests the runner still waits on are announced again at the next
                    // connection; the others are gone with it.
                    self?.authPrompt.closeAll()
                    // The runner was restarted, or the guest: try again.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.listenForEvents() }
                }
            }
        }
    }

    private lazy var authPrompt = AuthPrompt(machine: instance.name)

    private func answerAuthorisation(_ id: String, _ password: String?) {
        var answer: [String: Any] = ["id": id]
        if let password { answer["password"] = password }
        guard let body = try? JSONSerialization.data(withJSONObject: answer) else { return }
        log("Apps: authorisation \(password == nil ? "cancelled" : "answered")")
        ask("auth \(body.count)", body: body) { _ in }
    }

    private func take(event: [String: Any]) {
        if event["type"] as? String == "programs" {
            // A program was installed or removed in Ubuntu: the list is asked for again.
            log("Apps: the guest's programs changed")
            refreshPrograms()
            return
        }
        if event["type"] as? String == "auth", let id = event["id"] as? String {
            // A program asks for administrator rights: the dialogue of the Mac.
            log("Apps: authorisation requested for “\(event["action"] as? String ?? "")”")
            authPrompt.onAnswer = { [weak self] id, password in self?.answerAuthorisation(id, password) }
            authPrompt.show(
                id: id, message: event["message"] as? String ?? "", user: event["user"] as? String ?? "",
                error: event["error"] as? String ?? "")
            return
        }
        if event["type"] as? String == "auth-done", let id = event["id"] as? String {
            log("Apps: authorisation request ended")
            authPrompt.close(id: id)
            return
        }
        guard event["type"] as? String == "notification" else { return }
        let app = event["app"] as? String ?? ""
        let title = event["title"] as? String ?? ""
        let body = event["body"] as? String ?? ""
        // A notification that a desktop session received is shown by the desktop while its
        // window is on screen. A program with its own bus reaches the Mac only.
        guard event["desktop"] as? Bool != true || showsNotifications() else {
            log("Apps: notification from “\(app)” left to the desktop")
            return
        }
        log("Apps: notification from “\(app)”: “\(title)”")
        let center = UNUserNotificationCenter.current()
        // macOS shows no banner for the application in front unless a delegate asks for
        // it, and a Linux window that sends a notification is usually in front.
        center.delegate = NotificationPresenter.shared
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            guard granted else {
                log("Apps: notification from “\(app)” not shown: notifications are not allowed for Topwork"
                    + (error.map { " (\($0.localizedDescription))" } ?? ""))
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title.isEmpty ? app : title
            if !title.isEmpty, !app.isEmpty { content.subtitle = app }
            // Bodies may carry simple markup (<b>, <a>); the Mac shows plain text.
            content.body = body.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { error in
                log("Apps: notification from “\(app)”: \(error?.localizedDescription ?? "shown")")
            }
        }
    }

    /// Name and icon of the program a command belongs to, from the list kept for the manager.
    private func program(for command: String) -> (name: String, icon: NSImage?) {
        let directory = Self.cacheURL(instance)
        let text = (try? String(contentsOf: directory.appendingPathComponent("programs.tsv"), encoding: .utf8)) ?? ""
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3, command == fields[1] || command.hasPrefix(fields[1] + " ") else { continue }
            return (fields[0], NSImage(contentsOf: directory.appendingPathComponent(fields[2])))
        }
        let word = command.split(separator: " ").first.map(String.init) ?? command
        return ((word as NSString).lastPathComponent, nil)
    }

    /// Whether any Linux program has a window; the idle shutdown asks.
    var hasPrograms: Bool { !sessions.isEmpty || opening > 0 }
    private var opening = 0

    private func openProgram(_ command: String, patience: TimeInterval = 180, launcher: pid_t = 0) {
        if launcher > 0 { waitingLaunchers.insert(launcher) }
        // The launcher leaves the Dock when the last of its program's sessions has ended.
        func release() {
            waitingLaunchers.remove(launcher)
            if launcher > 0, !sessions.contains(where: { $0.launcher == launcher }) { kill(launcher, SIGTERM) }
        }
        let scale = Int((NSScreen.main?.backingScaleFactor ?? 2).rounded())
        let deadline = Date().addingTimeInterval(patience)
        let program = program(for: command)
        // Something to look at while the machine starts and the program draws its first window.
        let notice = LaunchNotice(name: program.name, icon: program.icon, machine: instance.name)
        var waited = false
        opening += 1
        func attempt() {
            LinuxAppSession.start(
                command, scale: max(1, min(3, scale)), gpu: true, instance: instance, vm: vm,
                readResource: readResource, quiet: true
            ) { [weak self] session in
                guard let self else { return }
                guard let session else {
                    if Date() < deadline {
                        if !waited {
                            waited = true
                            notice.say("Starting Ubuntu…")
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { attempt() }
                    } else {
                        log("Apps: gave up on “\(command)”: the guest's runner did not answer")
                        self.opening -= 1
                        release()
                        notice.fail("Ubuntu did not answer. The virtual machine may need Topwork's app support (Set Up Apps in Topwork).")
                    }
                    return
                }
                self.opening -= 1
                session.launcher = launcher
                self.sessions.append(session)
                self.waitingLaunchers.remove(launcher)
                notice.say("Opening \(program.name)…")
                session.onFirstWindow = { notice.close() }
                session.onEnd = { [weak self, weak session] in
                    notice.close()
                    self?.sessions.removeAll { $0 === session }
                    release()
                }
                // A program that shows no window (or takes very long) does not keep the notice up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 45) { notice.close() }
            }
        }
        attempt()
    }

    static func listURL(_ instance: Instance) -> URL {
        instance.directory.appendingPathComponent("apps-list")
    }

    /// Asks the guest which programs are installed and leaves the answer in a file.
    private func listPrograms() {
        let url = Self.listURL(instance)
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else { return }
        device.connect(toPort: LinuxAppSession.guestPort) { result in
            guard case .success(let connection) = result else {
                try? "".write(to: url, atomically: true, encoding: .utf8)
                return
            }
            let descriptor = connection.fileDescriptor
            Thread.detachNewThread {
                _ = "list\n".withCString { write(descriptor, $0, 5) }
                var answer = Data()
                var buffer = [UInt8](repeating: 0, count: 65536)
                while true {
                    let got = read(descriptor, &buffer, buffer.count)
                    if got <= 0 { break }
                    answer.append(contentsOf: buffer[0..<got])
                }
                try? answer.write(to: url, options: .atomic)
                DispatchQueue.main.async { connection.close() }
            }
        }
    }

    private func takeRequest() {
        let url = Self.requestURL(instance)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        for line in text.split(separator: "\n") { handle(request: String(line)) }
    }

    /// The launchers whose programs are open, by process.
    private var launchers: Set<pid_t> { Set(sessions.map(\.launcher).filter { $0 > 0 }) }

    /// Ends the launcher apps: their programs are gone, or the machine stops.
    func endLaunchers() {
        for pid in launchers.union(waitingLaunchers) { kill(pid, SIGTERM) }
        waitingLaunchers.removeAll()
    }
    private var waitingLaunchers: Set<pid_t> = []

    private func handle(request line: String) {
        do {
            let words = line.split(separator: " ", maxSplits: 2).map(String.init)
            let fields = line.split(separator: "\t").map(String.init)
            if fields.count >= 3, fields[0] == "agent" {
                // agent <id> <verb> [payload in base64]: a request that is answered through
                // a file, from the command line and the MCP server.
                answerAgent(id: fields[1], verb: fields[2], payload: fields.count > 3 ? fields[3] : "")
            } else if fields.count >= 3, fields[0] == "launch", let pid = pid_t(fields[1]) {
                // launch <launcher's process> <command> <file>…: from a launcher app, which
                // stays in the Dock for as long as the program runs.
                openProgram(fields[2], files: Array(fields.dropFirst(3)), launcher: pid)
            } else if fields.count == 2, fields[0] == "raise", let pid = pid_t(fields[1]) {
                let mine = sessions.filter { $0.launcher == pid }
                guard !mine.isEmpty else { return }
                log("Apps: launcher \(pid) chosen: its \(mine.count) program(s) come to the front")
                mine.forEach { $0.raise() }
                LinuxApps.activateKeyWindowOnly()
            } else if fields.count == 2, fields[0] == "quit", let pid = pid_t(fields[1]) {
                sessions.filter { $0.launcher == pid }.forEach { $0.closeWindows() }
            } else if words.count == 3, words[0] == "run" || words[0] == "rungpu", let scale = Int(words[1]) {
                LinuxAppSession.start(
                    words[2], scale: scale, gpu: words[0] == "rungpu", instance: instance, vm: vm,
                    readResource: readResource
                ) { [weak self] session in
                    guard let self, let session else { return }
                    sessions.append(session)
                    session.onEnd = { [weak self, weak session] in
                        self?.sessions.removeAll { $0 === session }
                    }
                }
            } else if line.hasPrefix("openfiles\t") {
                let fields = line.split(separator: "\t").map(String.init)
                if fields.count >= 2 { openProgram(fields[1], files: Array(fields.dropFirst(2))) }
            } else if words.count >= 2, words[0] == "open" {
                openProgram(line.dropFirst(5).trimmingCharacters(in: .whitespaces))
            } else if words.first == "desktop" {
                onShowDesktop?()
            } else if words.first == "hidedesktop" {
                onHideDesktop?()
            } else if words.count == 3, words[0] == "pointer", let x = Double(words[1]), let y = Double(words[2]) {
                onPointerTest?(x, y)
            } else if words.count == 3, words[0] == "click", let x = Double(words[1]), let y = Double(words[2]) {
                // Test aid: a click at a place of the desktop window, given as fractions.
                onClickTest?(x, y)
            } else if words.count == 3, words[0] == "desktopsize", let w = Double(words[1]), let h = Double(words[2]) {
                // Test aid: gives the desktop window a content size in points.
                onDesktopSize?(w, h)
            } else if words.count == 2, words[0] == "auth-answer" {
                // Test aid: answers the authorisation dialogue with the content of a file.
                let password = (try? String(contentsOfFile: words[1], encoding: .utf8))?
                    .trimmingCharacters(in: .newlines)
                authPrompt.answerOpenDialogue(with: password)
            } else if words.first == "auth-cancel" {
                authPrompt.answerOpenDialogue(with: nil)
            } else if words.first == "usb" {
                // usb: lists the Mac's USB devices in the log; usb <name>: attaches or detaches one.
                onUSB?(words)
            } else if words.first == "programs" {
                refreshPrograms()
            } else if words.first == "list" {
                listPrograms()
            } else if words.first == "dump" {
                // The Dock icon of this process, as a picture.
                if let icon = NSApp.applicationIconImage,
                    let cg = icon.cgImage(forProposedRect: nil, context: nil, hints: nil),
                    let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
                {
                    try? png.write(to: instance.directory.appendingPathComponent("dock-icon.png"))
                }
                for window in NSApp.windows {
                    log("Apps: window on the Mac: \(type(of: window)) “\(window.title)” \(window.frame) visible \(window.isVisible)"
                        + " key \(window.isKeyWindow) responder \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "-")"
                        + " app active \(NSApp.isActive)")
                    // The authorisation dialogue as a picture.
                    if window is NSPanel, window.isVisible, window.title == "Authentication Required",
                        let view = window.contentView,
                        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                    {
                        // On the colour of the window: the view itself has no background.
                        if let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                            NSGraphicsContext.saveGraphicsState()
                            NSGraphicsContext.current = context
                            window.effectiveAppearance.performAsCurrentDrawingAppearance {
                                NSColor.windowBackgroundColor.setFill()
                                NSRect(origin: .zero, size: bitmap.size).fill()
                            }
                            NSGraphicsContext.restoreGraphicsState()
                        }
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        try? bitmap.representation(using: .png, properties: [:])?
                            .write(to: instance.directory.appendingPathComponent("auth-dialogue.png"))
                    }
                }
                sessions.forEach { $0.dumpWindows() }
            } else {
                sessions.last?.script(line.split(separator: " ").map(String.init))
            }
        }
    }
}

/// A small panel in the middle of the screen while a Linux program is on its way: the
/// machine may have to start first, and the program takes a moment to draw.
extension LinuxApps {
    /// Makes this process the active app. Activation brings the key window forward, so
    /// the window meant must be key before this: all Linux programs of a machine are
    /// windows of one process, and the one used last would come up instead.
    static func activateKeyWindowOnly() {
        NSApp.activate(ignoringOtherApps: true)
    }
}

final class LaunchNotice {
    private let panel: NSPanel
    private let label = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let name: String

    init(name: String, icon: NSImage?, machine: String) {
        self.name = name
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 150),
            styleMask: [.titled, .fullSizeContentView, .hudWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false

        let image = NSImageView(image: icon ?? NSApp.applicationIconImage ?? NSImage())
        image.imageScaling = .scaleProportionallyUpOrDown
        label.stringValue = "Opening \(name)…"
        label.alignment = .center
        label.textColor = .white
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 3
        let caption = NSTextField(labelWithString: machine)
        caption.textColor = .lightGray
        caption.font = .systemFont(ofSize: 11)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.startAnimation(nil)

        let stack = NSStackView(views: [image, label, caption, spinner])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = NSView()
        panel.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            image.widthAnchor.constraint(equalToConstant: 48), image.heightAnchor.constraint(equalToConstant: 48),
            stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor),
        ])
        panel.center()
        panel.orderFrontRegardless()
    }

    func say(_ text: String) { label.stringValue = text }

    func close() { panel.orderOut(nil) }

    /// The program will not come: says why, and goes away with a click or by itself.
    func fail(_ text: String) {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        label.stringValue = "\(name) could not be opened. \(text)"
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [panel] in panel.orderOut(nil) }
    }
}


/// Notifications of Linux apps are shown as banners while a window of the virtual machine
/// is in front.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationPresenter()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}
