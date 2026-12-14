import AppKit
import CVirgl
import CoreVideo
import IOSurface
import Virtualization

/// Prototype: a virtio-gpu device implemented by this app instead of by the framework.
///
/// It uses the custom Virtio device API that macOS 27 added. The guest's stock `virtio_gpu`
/// driver binds to it. There are two modes:
///
/// - 2D: the guest renders in software and sends pixels, exactly as with the framework's
///   device. This proves the path (own device, own presentation).
/// - Accelerated: the device also offers the virgl feature. The guest's Mesa sends OpenGL
///   command streams, and virglrenderer replays them on the Mac's GPU.
///
/// The framework calls the device on `queue`. In accelerated mode the work is passed on to
/// one fixed thread, because OpenGL contexts are bound to a thread. Frames are handed to the
/// main queue for display.
@available(macOS 27.0, *)
final class CustomGPU: NSObject, VZCustomVirtioDeviceConfigurationDelegate,
    VZCustomVirtioDeviceDelegate
{
    static let virtioDeviceID: UInt16 = 16
    static let headerSize = 24

    /// The size the guest is told the display has. Changed with `setDisplaySize`.
    private(set) var width: Int
    private(set) var height: Int
    /// Called on the main queue with each new frame: something a layer can show (a `CGImage`
    /// or an `IOSurface`) and its size in pixels.
    var onFrame: ((Any, Int, Int) -> Void)?
    /// Called on the main queue when the guest's pointer changes or moves, in accelerated
    /// mode: its picture (nil when hidden) and where its top-left corner is, in frame
    /// pixels. In the other modes the pointer is drawn into the frame.
    var onPointer: ((CGImage?, Int, Int) -> Void)?
    /// Called on the main queue, once, when the guest's desktop starts drawing on this device.
    /// Until then the picture worth showing is on the framework's display: the firmware, and
    /// on the first boot the text console of the install.
    var onGuestActive: (() -> Void)?

    /// Called once, on a background queue, when the renderer has not come back from the
    /// guest's commands for `Self.stallLimit` seconds (a hang inside OpenGL on the Mac).
    var onStall: (() -> Void)?
    static let stallLimit: TimeInterval = 20
    private let stallLock = NSLock()
    private var renderingSince: Date?
    private var stallReported = false
    private var stallTimer: DispatchSourceTimer?

    private func noteRendering(_ since: Date?) {
        stallLock.lock()
        renderingSince = since
        stallLock.unlock()
    }

    /// Started with the first commands. Runs apart from the device's queue and the main
    /// queue, which may both be waiting for the renderer.
    private func watchForStalls() {
        guard stallTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stallLock.lock()
            let since = self.renderingSince
            let report = !self.stallReported && since.map { Date().timeIntervalSince($0) > Self.stallLimit } == true
            if report { self.stallReported = true }
            self.stallLock.unlock()
            if report {
                log("Custom GPU: the renderer has not answered for \(Int(Self.stallLimit)) s")
                self.onStall?()
            }
        }
        timer.resume()
        stallTimer = timer
        // Test aid: TOPWORK_TEST_STALL_AFTER=<seconds> holds the render thread once, as a
        // hang inside OpenGL would.
        if let text = ProcessInfo.processInfo.environment["TOPWORK_TEST_STALL_AFTER"],
            let seconds = Double(text), let renderThread
        {
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
                log("Custom GPU: test stall begins")
                self?.noteRendering(Date())
                renderThread.sync { sleep(UInt32(Self.stallLimit) + 40) }
                self?.noteRendering(nil)
            }
        }
    }
    private var driverIsLinux = false
    private var guestActiveReported = false

    private let queue = DispatchQueue(label: "custom-gpu")
    private var provider: VZCustomVirtioDeviceDelegateProvider?
    private var device: VZCustomVirtioDevice?
    private var resources: [UInt32: Resource] = [:]
    private var scanoutResource: UInt32 = 0
    private var cursor = Cursor()
    private var commandCounts: [UInt32: Int] = [:]
    private var frames = 0
    private var errors = 0
    private var lastReport = Date()
    private let frameLock = NSLock()
    private var framePending = false
    private var lastFrame: Any?
    /// Frames stay on the GPU: each is copied there into one of these surfaces, taken in
    /// turn so that the one on screen is not drawn into. `TOPWORK_READBACK=1` goes back to
    /// reading every frame into memory.
    private var frameSurfaces: [IOSurface] = []
    private var frameSurfaceNext = 0
    private let readsBack = ProcessInfo.processInfo.environment["TOPWORK_READBACK"] != nil

    // Accelerated mode
    private(set) var accelerated: Bool
    private var renderThread: RenderThread?
    /// Guest memory behind each resource. Kept alive while virglrenderer points into it.
    private var backings: [UInt32: [VZGuestMemoryMapping]] = [:]
    private var sizes: [UInt32: (width: Int, height: Int)] = [:]
    /// Blob resources currently mapped into the host-visible region: offset and length.
    private var blobMappings: [UInt32: (offset: UInt64, length: UInt64)] = [:]
    /// Commands whose answer waits for the GPU to finish the work before them.
    private var fenced: [(fence: UInt32, element: VZVirtioQueueElement, response: Data)] = []
    /// Fenced commands of contexts with their own timelines (Vulkan).
    private var contextFenced:
        [(ctx: UInt32, ring: UInt32, fence: UInt64, element: VZVirtioQueueElement, response: Data)] = []
    /// Capsets offered: VIRGL, VIRGL2 and, with the Vulkan backend, VENUS.
    private var capsetCount: UInt32 { vulkan && vg_has_vulkan() ? 3 : 2 }
    private var pollTimer: DispatchSourceTimer?

    /// Vulkan (experimental): offer what the guest's Venus driver looks for. See NOTES.md.
    private let vulkan: Bool
    /// Size of the region where host memory is mapped into the guest (shared memory ID 1).
    static let hostVisibleRegionSize: UInt64 = 8 << 30

    init(width: Int, height: Int, accelerated: Bool = false, vulkan: Bool = false) {
        self.width = width
        self.height = height
        self.accelerated = accelerated
        self.vulkan = vulkan && accelerated
        super.init()
        guard accelerated else { return }
        let thread = RenderThread()
        thread.start()
        var result: Int32 = 0
        thread.sync { result = vg_init(self.vulkan) }
        if result == 0, self.vulkan {
            log("Custom GPU: Vulkan backend \(vg_has_vulkan() ? "started" : "not available in this build")")
        }
        if result == 0 {
            renderThread = thread
            log("Custom GPU: virglrenderer started on \(String(cString: vg_host_description()))")
        } else {
            self.accelerated = false
            log("Custom GPU: virglrenderer failed to start (\(result)); using 2D only")
        }
    }

    /// Writes the most recent frame as a PNG. A debugging aid: it works with the screen
    /// locked, when the window itself cannot be captured. Main queue only.
    func saveLastFrame(to url: URL) -> Bool {
        let image: CGImage
        if let surface = lastFrame as? IOSurface {
            guard let copy = Self.makeImage(surface) else { return false }
            image = copy
        } else if let lastFrame, CFGetTypeID(lastFrame as CFTypeRef) == CGImage.typeID {
            image = lastFrame as! CGImage
        } else {
            return false
        }
        guard
            let destination = CGImageDestinationCreateWithURL(
                url as CFURL, "public.png" as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }

    /// Tells the guest that the display has a new size. The guest driver then asks for the
    /// display information again and the desktop follows, as with a monitor hotplug.
    func setDisplaySize(width newWidth: Int, height newHeight: Int) {
        queue.async { [self] in
            guard newWidth != width || newHeight != height else { return }
            width = newWidth
            height = newHeight
            // Before the VM exists the new size is simply what the guest will be told first.
            guard let device else { return }
            // events_read bit 0 is VIRTIO_GPU_EVENT_DISPLAY. The guest acknowledges by writing
            // events_clear, which this API does not show us, so the bit stays set. That only
            // means every later change makes the guest ask again, which is what we want.
            device.update(
                VZVirtioDeviceSpecificConfiguration(configurationData: configData(events: 1))
            ) { error in
                if let error { log("Custom GPU: display change failed: \(error.localizedDescription)") }
            }
            log("Custom GPU: display is now \(newWidth)x\(newHeight)")
        }
    }

    /// struct virtio_gpu_config: events_read, events_clear, num_scanouts, num_capsets,
    /// blob_alignment. Later updates must have the size the device was created with.
    private func configData(events: UInt32) -> Data {
        var data = Data(count: 20)
        data.storeLE(events, at: 0)
        data.storeLE(UInt32(1), at: 8)
        if accelerated { data.storeLE(capsetCount, at: 12) }  // VIRGL, VIRGL2, maybe VENUS
        if vulkan { data.storeLE(UInt32(vm_page_size), at: 16) }
        return data
    }

    func makeConfiguration() -> VZCustomVirtioDeviceConfiguration {
        let config = VZCustomVirtioDeviceConfiguration()
        config.deviceID = Self.virtioDeviceID
        config.pciClassID = 0x03  // display controller
        // VGA compatible, not "other": Linux then marks the device as the boot display
        // (`boot_vga`). GDM of Ubuntu 26.04 waits 10 seconds for a display with that mark
        // before it starts the login screen, and GNOME Shell prefers it as its GPU.
        config.pciSubclassID = 0x00
        config.virtioQueueCount = 2  // control, cursor
        if accelerated {
            config.optionalFeatures.subset0 |= 1  // VIRTIO_GPU_F_VIRGL
        }
        if vulkan {
            // VIRTIO_GPU_F_RESOURCE_BLOB (3), VIRTIO_GPU_F_CONTEXT_INIT (4), and the
            // host-visible region, VIRTIO_GPU_SHM_ID_HOST_VISIBLE (1).
            // VIRTIO_GPU_F_BLOB_ALIGNMENT (5): the Mac maps memory into the guest in 16 KB
            // pages, the guest counts in 4 KB ones. A guest with Linux 7.2 or later passes
            // this value on to Mesa, which then sizes and places its blobs to fit.
            config.optionalFeatures.subset0 |= 1 << 3 | 1 << 4 | 1 << 5
            config.sharedMemoryRegions = [
                VZVirtioSharedMemoryRegionConfiguration(
                    regionID: 1, size: Self.hostVisibleRegionSize)
            ]
        }
        config.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(
            configurationData: configData(events: 0))
        let provider = VZCustomVirtioDeviceDelegateProvider(deviceQueue: queue, delegate: self)
        self.provider = provider
        config.provider = provider
        return config
    }

    // MARK: VZCustomVirtioDeviceConfigurationDelegate

    func customVirtioConfiguration(
        _ deviceConfiguration: VZCustomVirtioDeviceConfiguration,
        didCreateDevice device: VZCustomVirtioDevice
    ) {
        device.delegate = self
        self.device = device
        log("Custom GPU: device created")
    }

    // MARK: VZCustomVirtioDeviceDelegate

    func customVirtioDeviceDidAcceptDriverOk(_ device: VZCustomVirtioDevice) {
        let features = device.negotiatedFeatures
        // The firmware's driver does not take the virgl feature; the Linux one does.
        driverIsLinux = !accelerated || (features?.subset0 ?? 0) & 1 != 0
        log(
            "Custom GPU: guest driver is ready (features \(String(features?.subset0 ?? 0, radix: 16)) "
                + "\(String(features?.subset1 ?? 0, radix: 16)))")
    }

    func customVirtioDeviceWillReset(_ device: VZCustomVirtioDevice) {
        log("Custom GPU: reset")
        resources.removeAll()
        scanoutResource = 0
        cursor = Cursor()
        if let renderThread {
            renderThread.sync { vg_reset() }
            // The guest gave up on these; their queue no longer exists.
            fenced.removeAll()
            contextFenced.removeAll()
            backings.removeAll()
            sizes.removeAll()
        }
    }

    func customVirtioDevice(
        _ device: VZCustomVirtioDevice, didReceiveNotificationFor queue: VZVirtioQueue
    ) {
        if let renderThread {
            watchForStalls()
            noteRendering(Date())
            renderThread.sync {
                while let element = queue.nextElement() {
                    self.handleAccelerated(element, device: device)
                }
                self.completeFences()
            }
            noteRendering(nil)
            // Apple's shared memory calls must be made on this queue, not the render thread.
            let work = deviceQueueWork
            deviceQueueWork = []
            for item in work { item() }
            if !fenced.isEmpty || !contextFenced.isEmpty { startPolling() }
            return
        }
        while let element = queue.nextElement() {
            handle(element, device: device)
            element.returnToQueue()
        }
    }

    // MARK: Commands

    private enum Command {
        static let getDisplayInfo: UInt32 = 0x100
        static let resourceCreate2D: UInt32 = 0x101
        static let resourceUnref: UInt32 = 0x102
        static let setScanout: UInt32 = 0x103
        static let resourceFlush: UInt32 = 0x104
        static let transferToHost2D: UInt32 = 0x105
        static let attachBacking: UInt32 = 0x106
        static let detachBacking: UInt32 = 0x107
        static let getCapsetInfo: UInt32 = 0x108
        static let getCapset: UInt32 = 0x109
        static let resourceCreateBlob: UInt32 = 0x10c
        static let setScanoutBlob: UInt32 = 0x10d
        static let resourceMapBlob: UInt32 = 0x208
        static let resourceUnmapBlob: UInt32 = 0x209
        static let ctxCreate: UInt32 = 0x200
        static let ctxDestroy: UInt32 = 0x201
        static let ctxAttachResource: UInt32 = 0x202
        static let ctxDetachResource: UInt32 = 0x203
        static let resourceCreate3D: UInt32 = 0x204
        static let transferToHost3D: UInt32 = 0x205
        static let transferFromHost3D: UInt32 = 0x206
        static let submit3D: UInt32 = 0x207
        static let updateCursor: UInt32 = 0x300
        static let moveCursor: UInt32 = 0x301
    }

    private enum Response {
        static let okNoData: UInt32 = 0x1100
        static let okDisplayInfo: UInt32 = 0x1101
        static let okCapsetInfo: UInt32 = 0x1102
        static let okCapset: UInt32 = 0x1103
        static let okMapInfo: UInt32 = 0x1106
        static let errUnspec: UInt32 = 0x1200
        static let errInvalidResource: UInt32 = 0x1202
        static let errInvalidParameter: UInt32 = 0x1204
    }

    private func handle(_ element: VZVirtioQueueElement, device: VZCustomVirtioDevice) {
        guard element.readBuffersAvailableByteCount >= Self.headerSize,
            let request = try? element.readBytes(
                withExactLength: element.readBuffersAvailableByteCount)
        else { return }
        let type = request.loadLE(UInt32.self, at: 0)
        commandCounts[type, default: 0] += 1

        var payload = Data()
        var status = Response.okNoData
        switch type {
        case Command.getDisplayInfo:
            status = Response.okDisplayInfo
            payload = Data(count: 16 * 24)
            payload.storeLE(UInt32(width), at: 8)
            payload.storeLE(UInt32(height), at: 12)
            payload.storeLE(UInt32(1), at: 16)  // enabled

        case Command.resourceCreate2D where request.count >= 40:
            let id = request.loadLE(UInt32.self, at: 24)
            let w = Int(request.loadLE(UInt32.self, at: 32))
            let h = Int(request.loadLE(UInt32.self, at: 36))
            if id == 0 || w == 0 || h == 0 || w > 16384 || h > 16384 {
                status = Response.errInvalidParameter
            } else {
                resources[id] = Resource(
                    width: w, height: h, format: request.loadLE(UInt32.self, at: 28))
            }

        case Command.resourceUnref where request.count >= 28:
            let id = request.loadLE(UInt32.self, at: 24)
            resources[id] = nil
            if scanoutResource == id { scanoutResource = 0 }

        case Command.attachBacking where request.count >= 32:
            let id = request.loadLE(UInt32.self, at: 24)
            let count = Int(request.loadLE(UInt32.self, at: 28))
            guard let resource = resources[id], request.count >= 32 + count * 16 else {
                status = Response.errInvalidResource
                break
            }
            var backing: [Resource.Segment] = []
            var start = 0
            for index in 0..<count {
                let address = request.loadLE(UInt64.self, at: 32 + index * 16)
                let length = Int(request.loadLE(UInt32.self, at: 40 + index * 16))
                guard
                    let mapping = device.guestMemoryMapping(
                        atPhysicalAddress: address, length: length)
                else {
                    status = Response.errUnspec
                    break
                }
                backing.append(.init(mapping: mapping, start: start, length: length))
                start += length
            }
            if status == Response.okNoData { resource.backing = backing }

        case Command.detachBacking where request.count >= 28:
            resources[request.loadLE(UInt32.self, at: 24)]?.backing = []

        case Command.transferToHost2D where request.count >= 52:
            let rect = request.loadRect(at: 24)
            let offset = Int(request.loadLE(UInt64.self, at: 40))
            guard let resource = resources[request.loadLE(UInt32.self, at: 48)] else {
                status = Response.errInvalidResource
                break
            }
            if !resource.copyFromBacking(rect: rect, offset: offset) {
                status = Response.errInvalidParameter
            }

        case Command.setScanout where request.count >= 48:
            scanoutResource = request.loadLE(UInt32.self, at: 44)

        case Command.resourceFlush where request.count >= 44:
            if request.loadLE(UInt32.self, at: 40) == scanoutResource { present() }

        case Command.updateCursor where request.count >= 48:
            cursor.x = Int(request.loadLE(UInt32.self, at: 28))
            cursor.y = Int(request.loadLE(UInt32.self, at: 32))
            cursor.resource = request.loadLE(UInt32.self, at: 40)
            cursor.hotX = Int(request.loadLE(UInt32.self, at: 44))
            cursor.hotY = request.count >= 52 ? Int(request.loadLE(UInt32.self, at: 48)) : 0
            // The cursor picture is sampled when the guest sets it.
            cursor.image = resources[cursor.resource]?.makeImage(alpha: true)
            present()

        case Command.moveCursor where request.count >= 36:
            cursor.x = Int(request.loadLE(UInt32.self, at: 28))
            cursor.y = Int(request.loadLE(UInt32.self, at: 32))
            present()

        default:
            status = Response.errUnspec
        }

        guard element.writeBuffersAvailableByteCount >= Self.headerSize else { return }
        try? element.write(
            makeResponse(status, payload: payload, to: request, room: element.writeBuffersAvailableByteCount))
    }

    /// The response header repeats the fence fields of the request.
    private func makeResponse(_ status: UInt32, payload: Data, to request: Data, room: Int) -> Data {
        var response = Data(count: Self.headerSize)
        response.storeLE(status, at: 0)
        response.storeLE(request.loadLE(UInt32.self, at: 4) & 1, at: 4)
        response.storeLE(request.loadLE(UInt64.self, at: 8), at: 8)
        response.storeLE(request.loadLE(UInt32.self, at: 16), at: 16)
        response[20] = request[request.startIndex + 20]
        response.append(payload)
        return response.count > room ? response.prefix(room) : response
    }

    // MARK: Accelerated commands

    /// Runs on the render thread. Follows QEMU's `virtio-gpu-virgl.c`: every command, the 2D
    /// ones included, goes to virglrenderer.
    private func handleAccelerated(_ element: VZVirtioQueueElement, device: VZCustomVirtioDevice) {
        guard element.readBuffersAvailableByteCount >= Self.headerSize,
            let request = try? element.readBytes(
                withExactLength: element.readBuffersAvailableByteCount)
        else {
            element.returnToQueue()
            return
        }
        let type = request.loadLE(UInt32.self, at: 0)
        let ctx = request.loadLE(UInt32.self, at: 16)
        commandCounts[type, default: 0] += 1
        func word(_ index: Int) -> UInt32 { request.loadLE(UInt32.self, at: 24 + index * 4) }

        var payload = Data()
        var status = Response.okNoData
        func check(_ result: Int32) { if result != 0 { status = Response.errUnspec } }

        switch type {
        case Command.getDisplayInfo:
            status = Response.okDisplayInfo
            payload = Data(count: 16 * 24)
            payload.storeLE(UInt32(width), at: 8)
            payload.storeLE(UInt32(height), at: 12)
            payload.storeLE(UInt32(1), at: 16)

        case Command.getCapsetInfo where request.count >= 28:
            var id: UInt32 = 0
            var version: UInt32 = 0
            var size: UInt32 = 0
            if word(0) < capsetCount { vg_capset_info(word(0), &id, &version, &size) }
            status = Response.okCapsetInfo
            payload = Data(count: 16)
            payload.storeLE(id, at: 0)
            payload.storeLE(version, at: 4)
            payload.storeLE(size, at: 8)

        case Command.getCapset where request.count >= 32:
            var id: UInt32 = 0
            var version: UInt32 = 0
            var size: UInt32 = 0
            guard word(0) == 1 || word(0) == 2 || (word(0) == 4 && capsetCount == 3) else {
                status = Response.errInvalidParameter
                break
            }
            vg_capset_info(word(0) == 4 ? 2 : word(0) - 1, &id, &version, &size)
            payload = Data(count: Int(size))
            payload.withUnsafeMutableBytes { vg_fill_caps(word(0), word(1), $0.baseAddress) }
            status = Response.okCapset

        case Command.resourceCreate2D where request.count >= 40:
            // PIPE_TEXTURE_2D, VIRGL_BIND_RENDER_TARGET, Y_0_TOP
            check(vg_resource_create(word(0), 2, word(1), 1 << 1, word(2), word(3), 1, 1, 0, 0, 1))
            sizes[word(0)] = (Int(word(2)), Int(word(3)))

        case Command.resourceCreate3D where request.count >= 68:
            check(
                vg_resource_create(
                    word(0), word(1), word(2), word(3), word(4), word(5), word(6), word(7),
                    word(8), word(9), word(10)))
            sizes[word(0)] = (Int(word(4)), Int(word(5)))

        case Command.resourceUnref where request.count >= 28:
            vg_resource_unref(word(0))
            backings[word(0)] = nil
            sizes[word(0)] = nil
            if scanoutResource == word(0) { scanoutResource = 0 }

        case Command.attachBacking where request.count >= 32:
            let count = Int(word(1))
            guard request.count >= 32 + count * 16 else {
                status = Response.errInvalidParameter
                break
            }
            var mappings: [VZGuestMemoryMapping] = []
            var vectors: [iovec] = []
            for index in 0..<count {
                let address = request.loadLE(UInt64.self, at: 32 + index * 16)
                let length = Int(request.loadLE(UInt32.self, at: 40 + index * 16))
                guard
                    let mapping = device.guestMemoryMapping(
                        atPhysicalAddress: address, length: length)
                else {
                    status = Response.errUnspec
                    break
                }
                mappings.append(mapping)
                vectors.append(iovec(iov_base: mapping.mutableBytes, iov_len: length))
            }
            if status == Response.okNoData {
                check(vg_attach(word(0), vectors, UInt32(vectors.count)))
                if status == Response.okNoData { backings[word(0)] = mappings }
            }

        case Command.detachBacking where request.count >= 28:
            vg_detach(word(0))
            backings[word(0)] = nil

        case Command.transferToHost2D where request.count >= 52:
            let offset = request.loadLE(UInt64.self, at: 40)
            check(
                vg_transfer(
                    true, request.loadLE(UInt32.self, at: 48), 0, 0, 0, 0,
                    word(0), word(1), 0, word(2), word(3), 1, offset))

        case Command.transferToHost3D where request.count >= 72,
            Command.transferFromHost3D where request.count >= 72:
            let offset = request.loadLE(UInt64.self, at: 48)
            check(
                vg_transfer(
                    type == Command.transferToHost3D, word(8), ctx, word(9), word(10), word(11),
                    word(0), word(1), word(2), word(3), word(4), word(5), offset))

        case Command.ctxCreate where request.count >= 96:
            let length = min(Int(word(0)), 64)
            let name = request.subdata(in: (request.startIndex + 32)..<(request.startIndex + 32 + length))
            name.withUnsafeBytes {
                let text = $0.bindMemory(to: CChar.self).baseAddress
                // With context types the second word names the capset the context is for.
                if vulkan, word(1) & 0xff != 0 {
                    let result = vg_ctx_create_with_capset(ctx, word(1) & 0xff, UInt32(length), text)
                    log("Custom GPU: context \(ctx) for capset \(word(1) & 0xff): \(result)")
                    check(result)
                } else {
                    check(vg_ctx_create(ctx, UInt32(length), text))
                }
            }

        case Command.ctxDestroy:
            vg_ctx_destroy(ctx)

        case Command.ctxAttachResource where request.count >= 28:
            vg_ctx_attach(ctx, word(0))

        case Command.ctxDetachResource where request.count >= 28:
            vg_ctx_detach(ctx, word(0))

        case Command.submit3D where request.count >= 32:
            let size = Int(word(0))
            guard size % 4 == 0, request.count >= 32 + size else {
                status = Response.errInvalidParameter
                break
            }
            var words = [UInt32](repeating: 0, count: size / 4)
            words.withUnsafeMutableBytes { buffer in
                request.copyBytes(
                    to: buffer, from: (request.startIndex + 32)..<(request.startIndex + 32 + size))
                check(vg_submit(buffer.baseAddress, ctx, UInt32(size / 4)))
            }

        case Command.setScanout where request.count >= 48:
            scanoutResource = request.loadLE(UInt32.self, at: 44)

        case Command.setScanoutBlob where vulkan && request.count >= 56:
            scanoutResource = request.loadLE(UInt32.self, at: 44)
            sizes[scanoutResource] = (Int(word(6)), Int(word(7)))

        case Command.resourceCreateBlob where vulkan && request.count >= 56:
            let count = Int(word(3))
            guard request.count >= 56 + count * 16 else {
                status = Response.errInvalidParameter
                break
            }
            var mappings: [VZGuestMemoryMapping] = []
            var vectors: [iovec] = []
            for index in 0..<count {
                let address = request.loadLE(UInt64.self, at: 56 + index * 16)
                let length = Int(request.loadLE(UInt32.self, at: 64 + index * 16))
                guard
                    let mapping = device.guestMemoryMapping(
                        atPhysicalAddress: address, length: length)
                else {
                    status = Response.errUnspec
                    break
                }
                mappings.append(mapping)
                vectors.append(iovec(iov_base: mapping.mutableBytes, iov_len: length))
            }
            if status == Response.okNoData {
                let result = vg_resource_create_blob(
                    word(0), ctx, word(1), word(2), request.loadLE(UInt64.self, at: 40),
                    request.loadLE(UInt64.self, at: 48), vectors, UInt32(vectors.count))
                check(result)
                if result == 0 {
                    backings[word(0)] = mappings
                } else {
                    log(
                        "Custom GPU: blob \(word(0)) (mem \(word(1)), flags \(word(2)), "
                            + "size \(request.loadLE(UInt64.self, at: 48))) failed: \(result)")
                }
            }

        case Command.resourceMapBlob where vulkan && request.count >= 40:
            // Answers on its own: mapping into the guest finishes later, on the device queue.
            mapBlob(word(0), offset: request.loadLE(UInt64.self, at: 32), request: request,
                element: element, device: device)
            return

        case Command.resourceUnmapBlob where vulkan && request.count >= 28:
            if let mapping = blobMappings.removeValue(forKey: word(0)),
                let region = device.sharedMemoryRegions.first
            {
                deviceQueueWork.append {
                    region.unmapMemory(atOffset: mapping.offset, size: mapping.length) { error in
                        if let error {
                            log("Custom GPU: unmap failed: \(error.localizedDescription)")
                        }
                    }
                }
            }
            check(vg_resource_unmap(word(0)))

        case Command.resourceFlush where request.count >= 44:
            if request.loadLE(UInt32.self, at: 40) == scanoutResource { present() }

        case Command.updateCursor where request.count >= 48:
            cursor.x = Int(request.loadLE(UInt32.self, at: 28))
            cursor.y = Int(request.loadLE(UInt32.self, at: 32))
            cursor.resource = request.loadLE(UInt32.self, at: 40)
            cursor.hotX = Int(request.loadLE(UInt32.self, at: 44))
            cursor.hotY = request.count >= 52 ? Int(request.loadLE(UInt32.self, at: 48)) : 0
            cursor.image = acceleratedCursorImage(cursor.resource)
            if readsBack { present() } else { presentPointer() }

        case Command.moveCursor where request.count >= 36:
            cursor.x = Int(request.loadLE(UInt32.self, at: 28))
            cursor.y = Int(request.loadLE(UInt32.self, at: 32))
            if readsBack { present() } else { presentPointer() }

        default:
            status = Response.errUnspec
        }

        if Self.probeGLErrors {
            let error = vg_gl_error()
            if error != 0 {
                log("Custom GPU: GL error \(error) after command 0x\(String(type, radix: 16)) ctx \(ctx) words \((0..<12).map { request.count >= 28 + $0 * 4 ? String(word($0)) : "-" })")
            }
        }
        if status >= Response.errUnspec { errors += 1 }
        guard element.writeBuffersAvailableByteCount >= Self.headerSize else {
            element.returnToQueue()
            return
        }
        let response = makeResponse(
            status, payload: payload, to: request, room: element.writeBuffersAvailableByteCount)
        // A fenced command is answered when the GPU has caught up with it.
        let flags = request.loadLE(UInt32.self, at: 4)
        if flags & 3 == 3 {
            // FENCE with INFO_RING_IDX: a fence on one of the context's own timelines.
            let ring = UInt32(request[request.startIndex + 20])
            let fence = request.loadLE(UInt64.self, at: 8)
            if vg_create_context_fence(ctx, ring, fence) == 0 {
                contextFenced.append((ctx, ring, fence, element, response))
                return
            }
        } else if flags & 1 != 0 {
            let fence = UInt32(truncatingIfNeeded: request.loadLE(UInt64.self, at: 8))
            if vg_create_fence(fence, ctx) == 0 {
                fenced.append((fence, element, response))
                return
            }
        }
        try? element.write(response)
        element.returnToQueue()
    }

    /// Render thread. Maps a host blob into the guest's host-visible region at the offset the
    /// guest chose. Apple's API wants pointer, offset and length aligned to the host page
    /// size (16 KB); the guest works in 4 KB pages, so this is where a mismatch shows.
    private func mapBlob(
        _ resource: UInt32, offset: UInt64, request: Data, element: VZVirtioQueueElement,
        device: VZCustomVirtioDevice
    ) {
        func answer(_ status: UInt32, info: UInt32 = 0) {
            var payload = Data(count: 8)
            payload.storeLE(info, at: 0)
            if status >= Response.errUnspec { errors += 1 }
            try? element.write(
                makeResponse(
                    status, payload: status == Response.okMapInfo ? payload : Data(), to: request,
                    room: element.writeBuffersAvailableByteCount))
            element.returnToQueue()
        }
        var pointer: UnsafeMutableRawPointer?
        var size: UInt64 = 0
        var info: UInt32 = 0
        let result = vg_resource_map(resource, &pointer, &size, &info)
        guard result == 0, let pointer, let region = device.sharedMemoryRegions.first else {
            log("Custom GPU: blob \(resource) cannot be mapped on the host (\(result))")
            answer(Response.errUnspec)
            return
        }
        let page = UInt64(vm_page_size)
        let length = (size + page - 1) / page * page
        let aligned =
            UInt64(UInt(bitPattern: pointer)) % page == 0 && offset % page == 0
        blobMapCount += 1
        if !aligned { blobMisaligned += 1 }
        if blobMapCount <= 20 || !aligned && blobMisaligned <= 20 {
            log(
                "Custom GPU: map blob \(resource): host \(pointer), size \(size), guest offset "
                    + "0x\(String(offset, radix: 16))\(aligned ? "" : " (not 16 KB aligned)")")
        }
        deviceQueueWork.append { [weak self] in
          region.mapMemory(pointer, atOffset: offset, size: length) { [weak self] error in
            // Device queue.
            guard let self else { return }
            if self.blobMapCount <= 20 {
                log("Custom GPU: map blob \(resource) finished: \(error?.localizedDescription ?? "ok"), info \(info)")
            }
            if let error {
                log("Custom GPU: mapping blob \(resource) failed: \(error.localizedDescription)")
                self.renderThread?.sync { _ = vg_resource_unmap(resource) }
                answer(Response.errUnspec)
            } else {
                self.renderThread?.sync {
                    self.blobMappings[resource] = (offset, length)
                }
                answer(Response.okMapInfo, info: info)
            }
          }
        }
    }
    /// Work the render thread leaves for the device queue; run after each batch of commands.
    private var deviceQueueWork: [() -> Void] = []
    private static let probeGLErrors = ProcessInfo.processInfo.environment["TOPWORK_GL_PROBE"] != nil
    private var blobMapCount = 0
    private var blobMisaligned = 0

    private func startPolling() {
        guard pollTimer == nil else { return }
        // Strict, with no leeway: the guest waits for these answers before its next frame, and
        // a timer the system is free to delay (App Nap, a locked screen) costs frame rate.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(
            deadline: .now() + .milliseconds(1), repeating: .milliseconds(1), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in self?.pollFences() }
        pollTimer = timer
        timer.resume()
    }

    private func pollFences() {
        renderThread?.sync { self.completeFences() }
        if fenced.isEmpty && contextFenced.isEmpty {
            pollTimer?.cancel()
            pollTimer = nil
        }
    }

    /// Render thread. Answers the fenced commands the GPU has caught up with.
    private func completeFences() {
        guard !fenced.isEmpty || !contextFenced.isEmpty else { return }
        var signalled: UInt32 = 0
        let any = vg_poll(&signalled)
        if !contextFenced.isEmpty {
            var buffer = [vg_context_fence](repeating: vg_context_fence(), count: 256)
            let count = Int(vg_take_context_fences(&buffer, 256))
            for item in buffer.prefix(count) {
                // A signalled fence also completes the earlier ones on the same timeline.
                let done = contextFenced.filter {
                    $0.ctx == item.ctx && $0.ring == item.ring && $0.fence <= item.fence
                }
                contextFenced.removeAll {
                    $0.ctx == item.ctx && $0.ring == item.ring && $0.fence <= item.fence
                }
                for entry in done {
                    try? entry.element.write(entry.response)
                    entry.element.returnToQueue()
                }
            }
        }
        guard any else { return }
        // Fences complete in order, so everything up to this one is done.
        let done = fenced.filter { Int32(bitPattern: signalled &- $0.fence) >= 0 }
        fenced.removeAll { Int32(bitPattern: signalled &- $0.fence) >= 0 }
        for item in done {
            try? item.element.write(item.response)
            item.element.returnToQueue()
        }
    }

    private func acceleratedImage(_ resource: UInt32) -> CGImage? {
        guard let size = sizes[resource], size.width > 0, size.height > 0,
            let pixels = malloc(size.width * size.height * 4)
        else { return nil }
        guard vg_read_resource(resource, UInt32(size.width), UInt32(size.height), pixels) == 0
        else {
            free(pixels)
            return nil
        }
        let data = Data(
            bytesNoCopy: pixels, count: size.width * size.height * 4, deallocator: .free)
        return Self.makeImage(data, width: size.width, height: size.height, alpha: false)
    }

    private func acceleratedCursorImage(_ resource: UInt32) -> CGImage? {
        var w: UInt32 = 0
        var h: UInt32 = 0
        guard resource != 0, let pixels = vg_cursor(resource, &w, &h), w > 0, h > 0 else {
            return nil
        }
        let data = Data(bytesNoCopy: pixels, count: Int(w) * Int(h) * 4, deallocator: .free)
        return Self.makeImage(data, width: Int(w), height: Int(h), alpha: true)
    }

    static func makeImage(_ data: Data, width: Int, height: Int, alpha: Bool) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let alphaInfo: CGImageAlphaInfo = alpha ? .premultipliedFirst : .noneSkipFirst
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | alphaInfo.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Linux programs as Mac windows: the picture in a guest resource, for a Linux window shown outside the
    /// desktop. The completion runs on the device queue.
    func readResource(_ id: UInt32, alpha: Bool, completion: @escaping (CGImage?) -> Void) {
        queue.async {
            var image: CGImage?
            if let size = self.sizes[id], size.width > 0, size.height > 0,
                let pixels = malloc(size.width * size.height * 4)
            {
                var result: Int32 = -1
                self.renderThread?.sync {
                    result = vg_read_resource(id, UInt32(size.width), UInt32(size.height), pixels)
                }
                if result == 0 {
                    let data = Data(
                        bytesNoCopy: pixels, count: size.width * size.height * 4, deallocator: .free)
                    image = Self.makeImage(data, width: size.width, height: size.height, alpha: alpha)
                } else {
                    free(pixels)
                }
            }
            completion(image)
        }
    }

    /// Linux programs as Mac windows: copies a rectangle of a guest resource into an IOSurface without
    /// leaving the GPU. The completion runs on the device queue.
    func copyResource(
        _ id: UInt32, crop: CGRect, into surface: IOSurface, completion: @escaping (Bool) -> Void
    ) {
        queue.async {
            var result: Int32 = -1
            self.renderThread?.sync {
                result = vg_copy_resource_to_surface(
                    id, Unmanaged.passUnretained(surface).toOpaque(), UInt32(crop.minX),
                    UInt32(crop.minY), UInt32(crop.width), UInt32(crop.height))
            }
            completion(result == 0)
        }
    }

    // MARK: Presentation

    private func present() {
        frames += 1
        reportIfDue()
        // Drop the frame if the main queue has not shown the previous one yet.
        frameLock.lock()
        let busy = framePending
        framePending = true
        frameLock.unlock()
        guard !busy else { return }

        if accelerated, !readsBack {
            let surface = copyScanoutToSurface()
            let active = driverIsLinux
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let surface {
                    if active, !self.guestActiveReported {
                        self.guestActiveReported = true
                        log("Custom GPU: the guest desktop is drawing on this device; showing it")
                        self.onGuestActive?()
                    }
                    self.lastFrame = surface
                    self.onFrame?(surface, surface.width, surface.height)
                }
                self.frameLock.lock()
                self.framePending = false
                self.frameLock.unlock()
            }
            return
        }

        guard
            var image = accelerated
                ? acceleratedImage(scanoutResource)
                : resources[scanoutResource]?.makeImage(alpha: false)
        else {
            frameLock.lock()
            framePending = false
            frameLock.unlock()
            return
        }
        if let pointer = cursor.image {
            image = compose(image, pointer: pointer) ?? image
        }
        let active = driverIsLinux
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if active, !self.guestActiveReported {
                self.guestActiveReported = true
                log("Custom GPU: the guest desktop is drawing on this device; showing it")
                self.onGuestActive?()
            }
            self.lastFrame = image
            self.onFrame?(image, image.width, image.height)
            self.frameLock.lock()
            self.framePending = false
            self.frameLock.unlock()
        }
    }

    /// The scanout copied on the GPU into the next surface of the pool. Render thread.
    private func copyScanoutToSurface() -> IOSurface? {
        guard let size = sizes[scanoutResource], size.width > 0, size.height > 0 else { return nil }
        if frameSurfaces.first?.width != size.width || frameSurfaces.first?.height != size.height {
            frameSurfaces = (0..<3).compactMap { _ in
                let surface = IOSurface(properties: [
                    .width: size.width, .height: size.height, .bytesPerElement: 4,
                    .pixelFormat: kCVPixelFormatType_32BGRA,
                ])
                // What the guest draws is sRGB; said outright so that every display shows
                // the same colours.
                if let surface, let space = CGColorSpace(name: CGColorSpace.sRGB)?.copyPropertyList() {
                    IOSurfaceSetValue(unsafeBitCast(surface, to: IOSurfaceRef.self), kIOSurfaceColorSpace, space)
                }
                return surface
            }
            frameSurfaceNext = 0
        }
        guard !frameSurfaces.isEmpty else { return nil }
        frameSurfaceNext = (frameSurfaceNext + 1) % frameSurfaces.count
        let surface = frameSurfaces[frameSurfaceNext]
        let result = vg_copy_resource_to_surface(
            scanoutResource, Unmanaged.passUnretained(surface).toOpaque(), 0, 0,
            UInt32(size.width), UInt32(size.height))
        return result == 0 ? surface : nil
    }

    /// The pointer goes to the window on its own: moving it costs no frame.
    private func presentPointer() {
        let image = cursor.image
        if ProcessInfo.processInfo.environment["TOPWORK_POINTER_DEBUG"] != nil {
            log("Custom GPU: cursor at \(cursor.x),\(cursor.y) hot \(cursor.hotX),\(cursor.hotY) resource \(cursor.resource)")
            if let image, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("topwork-cursor-\(cursor.resource).png"))
            }
        }
        // The position is that of the picture's top-left corner (the cursor plane of the
        // guest's driver). The hot spot is information for a host that draws its own
        // pointer; subtracting it placed pictures with a large hot spot (text cursor,
        // crosshair) up and left of the place where clicks arrive.
        let x = cursor.x, y = cursor.y
        DispatchQueue.main.async { [weak self] in self?.onPointer?(image, x, y) }
    }

    /// A copy in memory of a frame surface, for the debugging dump.
    static func makeImage(_ surface: IOSurface) -> CGImage? {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let data = Data(bytes: surface.baseAddress, count: surface.bytesPerRow * surface.height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: surface.width, height: surface.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: surface.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private func compose(_ frame: CGImage, pointer: CGImage) -> CGImage? {
        guard
            let context = CGContext(
                data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8,
                bytesPerRow: frame.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.noneSkipFirst.rawValue)
        else { return nil }
        context.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        // Core Graphics has its origin at the bottom left.
        context.draw(
            pointer,
            in: CGRect(
                x: cursor.x,
                y: frame.height - cursor.y - pointer.height,
                width: pointer.width, height: pointer.height))
        return context.makeImage()
    }

    private func reportIfDue() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastReport)
        guard elapsed >= 10 else { return }
        let summary = commandCounts.sorted { $0.key < $1.key }
            .map { "0x\(String($0.key, radix: 16)):\($0.value)" }.joined(separator: " ")
        log(
            String(
                format: "Custom GPU: %.1f frames/s, %d resources, %d errors, commands %@",
                Double(frames) / elapsed, accelerated ? sizes.count : resources.count, errors,
                summary))
        frames = 0
        commandCounts.removeAll()
        lastReport = now
    }

    private struct Cursor {
        var x = 0
        var y = 0
        var hotX = 0
        var hotY = 0
        var resource: UInt32 = 0
        var image: CGImage?
    }
}

// MARK: Resource

/// A host copy of a guest 2D resource. Four bytes per pixel, in the guest's byte order.
@available(macOS 27.0, *)
private final class Resource {
    struct Segment {
        let mapping: VZGuestMemoryMapping
        let start: Int
        let length: Int
    }

    let width: Int
    let height: Int
    let format: UInt32
    let pixels: UnsafeMutableRawPointer
    var backing: [Segment] = []

    init(width: Int, height: Int, format: UInt32) {
        self.width = width
        self.height = height
        self.format = format
        pixels = calloc(width * height, 4)
    }

    deinit { free(pixels) }

    /// TRANSFER_TO_HOST_2D: copies `rect` from the guest pages into the host copy.
    /// `offset` is where the first pixel of the rectangle is in the backing.
    func copyFromBacking(rect: (x: Int, y: Int, width: Int, height: Int), offset: Int) -> Bool {
        guard rect.x >= 0, rect.y >= 0, rect.width > 0, rect.height > 0,
            rect.x + rect.width <= width, rect.y + rect.height <= height
        else { return false }
        let stride = width * 4
        let rowBytes = rect.width * 4
        var segment = 0
        for row in 0..<rect.height {
            var source = offset + row * stride
            var destination = pixels + (rect.y + row) * stride + rect.x * 4
            var remaining = rowBytes
            while remaining > 0 {
                // Rows go forward through the backing, so the search does too.
                while segment < backing.count,
                    backing[segment].start + backing[segment].length <= source
                {
                    segment += 1
                }
                guard segment < backing.count, backing[segment].start <= source else {
                    return false
                }
                let inSegment = source - backing[segment].start
                let count = min(remaining, backing[segment].length - inSegment)
                memcpy(destination, backing[segment].mapping.mutableBytes + inSegment, count)
                source += count
                destination += count
                remaining -= count
            }
        }
        return true
    }

    func makeImage(alpha: Bool) -> CGImage? {
        // Formats 1 and 2 are B8G8R8A8 and B8G8R8X8, the ones a little-endian Linux guest uses.
        guard format == 1 || format == 2 else { return nil }
        let data = Data(bytes: pixels, count: width * height * 4)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let alphaInfo: CGImageAlphaInfo = alpha ? .premultipliedFirst : .noneSkipFirst
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | alphaInfo.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

// MARK: Showing frames

/// Puts the frames of the custom GPU in a view's layer, scaled to fit, and the guest's
/// pointer in a layer above them. Main queue only.
@available(macOS 27.0, *)
final class GuestDisplayLayers {
    private weak var view: NSView?
    private let pointerLayer = CALayer()
    private var frameSize = CGSize.zero
    private var pointerOrigin = CGPoint.zero
    private var pointerSize = CGSize.zero

    /// The view must be layer-backed already, with `contentsGravity` `.resizeAspect`.
    init(view: NSView) {
        self.view = view
        pointerLayer.contentsGravity = .resize
        pointerLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        view.layer?.addSublayer(pointerLayer)
    }

    /// Called after each frame is shown, while set.
    var onShown: (() -> Void)?

    /// Whether the frame on screen is absent or mostly black: Ubuntu has not drawn its
    /// login screen or desktop yet. A grid of points of the frame is read; the text of the
    /// console and the boot logo light few of them.
    var isBlank: Bool {
        guard let contents = view?.layer?.contents else { return true }
        let object = contents as CFTypeRef
        let side = 12
        if CFGetTypeID(object) == IOSurfaceGetTypeID() {
            let surface = unsafeBitCast(object, to: IOSurfaceRef.self)
            IOSurfaceLock(surface, .readOnly, nil)
            defer { IOSurfaceUnlock(surface, .readOnly, nil) }
            let width = IOSurfaceGetWidth(surface), height = IOSurfaceGetHeight(surface)
            let row = IOSurfaceGetBytesPerRow(surface)
            guard width > 0, height > 0, IOSurfaceGetBytesPerElement(surface) == 4 else { return false }
            let base = IOSurfaceGetBaseAddress(surface)
            var lit = 0
            for j in 0..<side {
                for i in 0..<side {
                    let x = (2 * i + 1) * width / (2 * side), y = (2 * j + 1) * height / (2 * side)
                    let pixel = base.load(fromByteOffset: y * row + x * 4, as: UInt32.self)
                    // Three colour bytes and one unused or alpha byte, in either order.
                    let bytes = [pixel & 0xff, (pixel >> 8) & 0xff, (pixel >> 16) & 0xff, pixel >> 24]
                    if bytes.filter({ $0 > 24 && $0 != 0xff }).count > 0 || bytes.filter({ $0 == 0xff }).count > 1 {
                        lit += 1
                    }
                }
            }
            return lit < side * side / 2
        }
        guard CFGetTypeID(object) == CGImage.typeID else { return false }
        let image = unsafeBitCast(object, to: CGImage.self)
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var lit = 0
        for index in stride(from: 0, to: pixels.count, by: 4) where pixels[index..<index + 3].contains(where: { $0 > 24 }) {
            lit += 1
        }
        return lit < side * side / 2
    }

    func show(_ contents: Any, width: Int, height: Int) {
        defer { onShown?() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view?.layer?.contents = contents
        CATransaction.commit()
        let size = CGSize(width: width, height: height)
        if size != frameSize {
            frameSize = size
            layout()
        }
    }

    func showPointer(_ image: CGImage?, x: Int, y: Int) {
        if ProcessInfo.processInfo.environment["TOPWORK_POINTER_DEBUG"] != nil {
            log("Custom GPU: pointer \(image.map { "\($0.width)x\($0.height)" } ?? "hidden") at \(x),\(y)")
        }
        pointerLayer.contents = image
        pointerOrigin = CGPoint(x: x, y: y)
        pointerSize = image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        layout()
    }

    /// Where the guest's pointer is, as fractions of the frame, for the pointer test.
    var pointerDescription: String {
        guard frameSize.width > 0 else { return "no frame" }
        return String(
            format: "guest pointer at %.3f,%.3f of the frame %dx%d", pointerOrigin.x / frameSize.width,
            pointerOrigin.y / frameSize.height, Int(frameSize.width), Int(frameSize.height))
    }

    /// Places the pointer over the frame as the view scales it. Call when the view's size
    /// changes.
    func layout() {
        guard let view, let layer = view.layer, frameSize.width > 0, frameSize.height > 0 else { return }
        let bounds = view.bounds
        let scale = min(bounds.width / frameSize.width, bounds.height / frameSize.height)
        let left = (bounds.width - frameSize.width * scale) / 2
        let top = (bounds.height - frameSize.height * scale) / 2
        let width = pointerSize.width * scale, height = pointerSize.height * scale
        let fromTop = top + pointerOrigin.y * scale
        // The frame's rows count downward; the layer may count either way.
        let y = layer.contentsAreFlipped() ? fromTop : bounds.height - fromTop - height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pointerLayer.frame = CGRect(x: left + pointerOrigin.x * scale, y: y, width: width, height: height)
        CATransaction.commit()
    }
}

// MARK: Window

/// A plain window that shows the frames of the custom GPU. It takes no input.
@available(macOS 27.0, *)
final class CustomGPUWindow {
    let window: NSWindow
    private let view = NSView()

    init(title: String, gpu: CustomGPU) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: gpu.width / 2, height: gpu.height / 2),
            styleMask: [.titled, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.contentsGravity = .resizeAspect
        window.contentView = view
        let layers = GuestDisplayLayers(view: view)
        gpu.onFrame = { layers.show($0, width: $1, height: $2) }
        gpu.onPointer = { layers.showPointer($0, x: $1, y: $2) }
    }

    func show() {
        window.orderFront(nil)
    }
}

// MARK: Little-endian helpers

extension Data {
    fileprivate func loadLE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var value: T = 0
        Swift.withUnsafeMutableBytes(of: &value) { buffer in
            _ = copyBytes(to: buffer, from: (startIndex + offset)..<(startIndex + offset + buffer.count))
        }
        return T(littleEndian: value)
    }

    fileprivate mutating func storeLE<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { buffer in
            replaceSubrange((startIndex + offset)..<(startIndex + offset + buffer.count), with: buffer)
        }
    }

    fileprivate func loadRect(at offset: Int) -> (x: Int, y: Int, width: Int, height: Int) {
        (
            Int(loadLE(UInt32.self, at: offset)), Int(loadLE(UInt32.self, at: offset + 4)),
            Int(loadLE(UInt32.self, at: offset + 8)), Int(loadLE(UInt32.self, at: offset + 12))
        )
    }
}

// MARK: Render thread

/// One thread that runs blocks one at a time, for code that must stay on the same thread.
private final class RenderThread: Thread {
    private let condition = NSCondition()
    private var job: (() -> Void)?

    override init() {
        super.init()
        name = "custom-gpu-render"
        stackSize = 8 << 20
    }

    override func main() {
        condition.lock()
        while true {
            while job == nil { condition.wait() }
            job?()
            job = nil
            condition.broadcast()
        }
    }

    /// Runs `block` on the thread and waits for it.
    func sync(_ block: () -> Void) {
        withoutActuallyEscaping(block) { escaping in
            condition.lock()
            job = escaping
            condition.broadcast()
            while job != nil { condition.wait() }
            condition.unlock()
        }
    }
}
