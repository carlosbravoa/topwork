import AppKit
import Compression
import Virtualization

/// Spike, not a feature yet: a Linux program shown in Mac windows, with no Linux desktop.
///
/// The guest runs Finestra's headless compositor, wdcomp, with the program as its only
/// client (see spike/apps/wdrun.py). wdcomp's frame channel is a vsock connection to this
/// class: windows, titles and damaged rectangles of pixels come up, and pointer, keyboard,
/// size and focus go down. Each Linux window becomes an NSWindow. The message layouts are
/// those of Finestra's compositor/src/ipc.h: a 4-byte big-endian length, a type byte, and
/// fixed binary fields.
final class LinuxAppSession: NSObject {
    static let guestPort: UInt32 = 5003
    typealias ResourceReader = (_ resource: UInt32, _ alpha: Bool, _ completion: @escaping (CGImage?) -> Void) -> Void

    private let instance: Instance
    private let connection: VZVirtioSocketConnection
    private let descriptor: Int32
    private var surfaces: [UInt32: LinuxSurface] = [:]
    private let writeQueue = DispatchQueue(label: "topwork.apps.write")
    var onEnd: (() -> Void)?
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
        readResource: ResourceReader?, completion: @escaping (LinuxAppSession?) -> Void
    ) {
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
            completion(nil)
            return
        }
        device.connect(toPort: guestPort) { result in
            guard case .success(let connection) = result else {
                log("Apps: nothing listens on vsock port \(guestPort) in the guest")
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

    private func handle(_ type: UInt8, _ p: Data) {
        switch Character(UnicodeScalar(type)) {
        case "W":
            guard p.count >= 20 else { return }
            let id = p.u32(0)
            let (title, _) = p.string(16)
            let surface = surfaces[id] ?? LinuxSurface(id: id, session: self, popupOf: nil, at: .zero)
            surfaces[id] = surface
            surface.window.title = title
            log("Apps: window \(id) “\(title)”")
        case "U":
            guard p.count >= 24 else { return }
            let id = p.u32(0)
            let parent = surfaces[p.u32(4)]
            let origin = NSPoint(x: Int(Int32(bitPattern: p.u32(8))), y: Int(Int32(bitPattern: p.u32(12))))
            surfaces[id]?.close()
            surfaces[id] = LinuxSurface(id: id, session: self, popupOf: parent, at: origin)
            log("Apps: popup \(id) at \(Int(origin.x)),\(Int(origin.y))")
        case "T":
            guard p.count >= 6 else { return }
            surfaces[p.u32(0)]?.window.title = p.string(4).0
        case "X", "H":
            guard p.count >= 4 else { return }
            let id = p.u32(0)
            surfaces[id]?.close()
            surfaces[id] = nil
            log("Apps: window \(id) closed")
        case "F":
            guard p.count >= 30, let surface = surfaces[p.u32(0)] else { return }
            surface.draw(
                x: Int(p.u32(4)), y: Int(p.u32(8)), width: Int(p.u32(12)), height: Int(p.u32(16)),
                fullWidth: Int(p.u32(20)), fullHeight: Int(p.u32(24)), scale: Int(max(1, p[29])),
                pixels: p.dropFirst(30))
            acknowledge(surface.id)
            counted(pixels: Int(p.u32(12)) * Int(p.u32(16)))
        case "M":
            // The window is in a GPU resource the host already has: read it there.
            guard p.count >= 34, let surface = surfaces[p.u32(0)], let readResource else { return }
            let id = surface.id
            let crop = CGRect(
                x: Int(p.u32(8)), y: Int(p.u32(12)), width: Int(p.u32(16)), height: Int(p.u32(20)))
            let scale = Int(max(1, p[32]))
            if ProcessInfo.processInfo.environment["TOPWORK_APPS_DEBUG"] != nil {
                log("Apps: window \(id) is resource \(p.u32(4)), \(crop) of \(p.u32(24))x\(p.u32(28)), scale \(scale)")
            }
            readResource(p.u32(4), p[33] != 0) { [weak self] image in
                let cropped = image?.cropping(to: crop)
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let cropped, let surface = self.surfaces[id] {
                        surface.draw(image: cropped, scale: scale)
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

    private func ended() {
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

    // MARK: Tests without a screen

    /// Writes every window's picture to `app-<id>.png` in the instance directory.
    func dumpWindows() {
        for surface in surfaces.values {
            surface.writePNG(to: instance.directory.appendingPathComponent("app-\(surface.id).png"))
        }
    }

    /// One scripted input line: `click <id> <x> <y>`, `key <id> <evdev code>`,
    /// `resize <id> <width> <height>`, `scroll <id> <x> <y> <pixels> <steps>`, `close <id>`. Positions are in points.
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
        case ("close", 1):
            send("K", u32: [surface.id])
        default:
            log("Apps: not understood: \(words.joined(separator: " "))")
        }
    }
}

/// One Linux window or popup, and the Mac window that shows it.
final class LinuxSurface: NSObject, NSWindowDelegate {
    let id: UInt32
    let window: NSWindow
    private(set) var scale = 1
    private weak var session: LinuxAppSession?
    private let view: LinuxSurfaceView
    private let isPopup: Bool
    private var pixels = Data()
    private var pixelWidth = 0
    private var pixelHeight = 0
    private var gpuImage: CGImage?
    /// The size the program last drew at, in points; a resize to it is not sent back.
    private var drawnSize = NSSize.zero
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
        view = LinuxSurfaceView(frame: window.contentLayoutRect)
        super.init()
        window.isReleasedWhenClosed = false
        window.contentView = view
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

    /// Lands a rectangle of RGBA pixels on the window's picture and shows it.
    func draw(
        x: Int, y: Int, width: Int, height: Int, fullWidth: Int, fullHeight: Int, scale: Int,
        pixels rectangle: Data
    ) {
        guard fullWidth > 0, fullHeight > 0, rectangle.count >= width * height * 4,
            x + width <= fullWidth, y + height <= fullHeight
        else { return }
        self.scale = scale
        if fullWidth != pixelWidth || fullHeight != pixelHeight {
            pixels = Data(count: fullWidth * fullHeight * 4)
            pixelWidth = fullWidth
            pixelHeight = fullHeight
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
        gpuImage = nil
        show(image(), width: fullWidth, height: fullHeight)
    }

    /// Shows a whole picture that came from the GPU.
    func draw(image: CGImage, scale: Int) {
        self.scale = scale
        gpuImage = image
        show(image, width: image.width, height: image.height)
    }

    private func show(_ picture: CGImage?, width fullWidth: Int, height fullHeight: Int) {
        // Without this the layer fades from each frame to the next.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.layer?.contents = picture
        view.layer?.contentsScale = CGFloat(scale)
        CATransaction.commit()

        let size = NSSize(width: fullWidth / scale, height: fullHeight / scale)
        if size != drawnSize {
            drawnSize = size
            if window.contentLayoutRect.size != size {
                // Keep the top-left corner where it is, as a Linux window would.
                let top = NSPoint(x: window.frame.minX, y: window.frame.maxY)
                window.setContentSize(size)
                if !isPopup || shown { window.setFrameTopLeftPoint(top) }
            }
        }
        if !shown {
            shown = true
            if isPopup { window.orderFront(nil) } else { window.makeKeyAndOrderFront(nil) }
        }
    }

    private func image() -> CGImage? {
        if let gpuImage { return gpuImage }
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: pixelWidth * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    func writePNG(to url: URL) {
        guard let image = image() else { return }
        let bitmap = NSBitmapImageRep(cgImage: image)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    // MARK: NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        let size = window.contentLayoutRect.size
        guard size != drawnSize, size.width >= 1, size.height >= 1 else { return }
        session?.send("C", u32: [id, UInt32(size.width), UInt32(size.height)])
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // The program decides: it may ask about unsaved work first.
        session?.send("K", u32: [id])
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) { session?.sendFocus(id, true) }
    func windowDidResignKey(_ notification: Notification) { session?.sendFocus(id, false) }
}

/// Without a title bar a window refuses the keyboard unless it says otherwise.
private final class LinuxWindow: NSWindow {
    override var canBecomeKey: Bool { !styleMask.contains(.borderless) }
    override var canBecomeMain: Bool { !styleMask.contains(.borderless) }
}

/// Shows the picture and turns Mac events into the compositor's.
final class LinuxSurfaceView: NSView {
    weak var surface: LinuxSurface?
    weak var session: LinuxAppSession?
    private var tracking: NSTrackingArea?
    private var heldModifiers: NSEvent.ModifierFlags = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .topLeft
        layer?.isOpaque = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The program moves its window by its own title bar (it asks with a message).
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self)
        addTrackingArea(area)
        tracking = area
    }

    private func pointer(_ event: NSEvent, kind: UInt8, arg: UInt32 = 0, value: Int32 = 0) {
        guard let surface, let session else { return }
        let point = convert(event.locationInWindow, from: nil)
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
    override func mouseDown(with event: NSEvent) { pointer(event, kind: 3, arg: 0, value: 1) }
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

    /// Modifier keys arrive as changes of the flags, not as key events.
    override func flagsChanged(with event: NSEvent) {
        guard let surface, let code = Self.evdev[event.keyCode] else { return }
        let flag: NSEvent.ModifierFlags
        switch event.keyCode {
        case 56, 60: flag = .shift
        case 59, 62: flag = .control
        case 58, 61: flag = .option
        case 55, 54: flag = .command
        case 57: flag = .capsLock
        default: return
        }
        session?.sendKey(surface.id, evdev: code, pressed: event.modifierFlags.contains(flag))
    }

    /// Mac virtual key codes to Linux evdev key codes, for an ANSI keyboard.
    private static let evdev: [UInt16: UInt32] = [
        0: 30, 11: 48, 8: 46, 2: 32, 14: 18, 3: 33, 5: 34, 4: 35, 34: 23, 38: 36, 40: 37, 37: 38,
        46: 50, 45: 49, 31: 24, 35: 25, 12: 16, 15: 19, 1: 31, 17: 20, 32: 22, 9: 47, 13: 17,
        7: 45, 16: 21, 6: 44,
        18: 2, 19: 3, 20: 4, 21: 5, 23: 6, 22: 7, 26: 8, 28: 9, 25: 10, 29: 11,
        27: 12, 24: 13, 33: 26, 30: 27, 42: 43, 41: 39, 39: 40, 50: 41, 43: 51, 47: 52, 44: 53,
        36: 28, 48: 15, 49: 57, 51: 14, 53: 1, 117: 111,
        123: 105, 124: 106, 125: 108, 126: 103, 115: 102, 119: 107, 116: 104, 121: 109,
        122: 59, 120: 60, 99: 61, 118: 62, 96: 63, 97: 64, 98: 65, 100: 66, 101: 67, 109: 68,
        103: 87, 111: 88,
        56: 42, 60: 54, 59: 29, 62: 97, 58: 56, 61: 100, 55: 125, 54: 126, 57: 58,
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

/// Spike: takes requests from `--apps`, in another process, through a file in the instance
/// directory, one per line: `run <scale> <command>`, `dump`, or a line for
/// `LinuxAppSession.script`.
final class LinuxApps {
    private let instance: Instance
    private let vm: VZVirtualMachine
    private let readResource: LinuxAppSession.ResourceReader?
    private var sessions: [LinuxAppSession] = []
    private var watcher: DispatchSourceFileSystemObject?

    init(instance: Instance, vm: VZVirtualMachine, readResource: LinuxAppSession.ResourceReader?) {
        self.instance = instance
        self.vm = vm
        self.readResource = readResource
    }

    static func requestURL(_ instance: Instance) -> URL {
        instance.directory.appendingPathComponent("apps-request")
    }

    func watchRequests() {
        let descriptor = open(instance.directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.takeRequest() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watcher = source
    }

    private func takeRequest() {
        let url = Self.requestURL(instance)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        for line in text.split(separator: "\n") {
            let words = line.split(separator: " ", maxSplits: 2).map(String.init)
            if words.count == 3, words[0] == "run" || words[0] == "rungpu", let scale = Int(words[1]) {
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
            } else if words.first == "dump" {
                sessions.forEach { $0.dumpWindows() }
            } else {
                sessions.last?.script(line.split(separator: " ").map(String.init))
            }
        }
    }
}
