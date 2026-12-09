import AccessoryAccess
import AppKit
import IOKit
import Virtualization

/// USB pass-through: USB devices of the Mac are attached to the running virtual machine.
///
/// The devices are provided by the AccessoryAccess framework and are captured by the
/// Virtualization framework (`VZUSBPassthroughDevice`) on the machine's XHCI controller.
/// The process requires the entitlement `com.apple.developer.accessory-access.usb`, which
/// is granted by a provisioning profile; without it the USB menu is not shown.
@available(macOS 27.0, *)
final class USBPassthrough: NSObject, AAUSBAccessoryListener, VZUSBController.Delegate, NSMenuDelegate {
    private struct Entry {
        let accessory: AAUSBAccessory
        let name: String
        var device: VZUSBPassthroughDevice?
    }

    private let vm: VZVirtualMachine
    private var entries: [UInt64: Entry] = [:]
    private var registered = false

    /// Whether the process is signed with the entitlement.
    static var isEntitled: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(
            task, "com.apple.developer.accessory-access.usb" as CFString, nil)
        return (value as? Bool) == true
    }

    init(vm: VZVirtualMachine) {
        self.vm = vm
        super.init()
        vm.usbControllers.first?.delegate = self
    }

    /// Registration with the accessory manager. Repeated calls have no effect.
    func start() {
        guard !registered else { return }
        registered = true
        AAUSBAccessoryManager.shared.registerListener(self, matchingCriteria: []) { [weak self] connected, error in
            DispatchQueue.main.async {
                if let error {
                    log("USB: the accessory listener could not be registered: \(error.localizedDescription)")
                    self?.registered = false
                    return
                }
                log("USB: \(connected.count) device(s) connected to the Mac")
                connected.forEach { self?.add($0) }
            }
        }
    }

    /// Registers again after the process became an ordinary application.
    ///
    /// The accessory manager presents its requests on behalf of the application and is
    /// documented for applications that appear in the Dock. A virtual machine that was
    /// started without its desktop is an accessory application until Show Desktop; a
    /// listener registered before that received no device.
    func restart() {
        guard registered else { return start() }
        AAUSBAccessoryManager.shared.unregisterListener(self) { [weak self] in
            DispatchQueue.main.async {
                self?.registered = false
                self?.start()
            }
        }
    }

    // MARK: AAUSBAccessoryListener (arbitrary thread)

    func usbAccessoryDidConnect(_ usbAccessory: AAUSBAccessory) {
        DispatchQueue.main.async { self.add(usbAccessory) }
    }

    func usbAccessoryDidDisconnect(_ usbAccessory: AAUSBAccessory) {
        DispatchQueue.main.async {
            if let entry = self.entries.removeValue(forKey: usbAccessory.registryID) {
                log("USB: “\(entry.name)” was disconnected from the Mac")
            }
        }
    }

    private func add(_ accessory: AAUSBAccessory) {
        let name = Self.name(of: accessory)
        entries[accessory.registryID] = Entry(accessory: accessory, name: name, device: nil)
        log("USB: “\(name)” is available")
        // macOS offers a device after the user chose "Use with Topwork VM" in the menu
        // bar item Virtual Machine Accessories. That choice is the request to use the
        // device in Ubuntu, so it is attached at once; the USB menu detaches it.
        if vm.state == .running { toggle(accessory.registryID) }
    }

    // MARK: VZUSBControllerDelegate

    func usbController(_ usbController: VZUSBController, usbPassthroughDeviceDidDisconnect device: VZUSBPassthroughDevice) {
        for (id, entry) in entries where entry.device === device {
            entries[id]?.device = nil
            log("USB: “\(entry.name)” was detached from the virtual machine")
        }
    }

    // MARK: Attach and detach

    private func toggle(_ id: UInt64) {
        guard let entry = entries[id], let controller = vm.usbControllers.first else { return }
        if let device = entry.device {
            controller.detach(device: device) { [weak self] error in
                if let error {
                    log("USB: “\(entry.name)” could not be detached: \(error.localizedDescription)")
                    self?.report("“\(entry.name)” could not be detached.", error)
                    return
                }
                self?.entries[id]?.device = nil
                log("USB: “\(entry.name)” detached from the virtual machine")
            }
            return
        }
        do {
            let device = try VZUSBPassthroughDevice(
                configuration: VZUSBPassthroughDeviceConfiguration(device: entry.accessory))
            controller.attach(device: device) { [weak self] error in
                if let error {
                    log("USB: “\(entry.name)” could not be attached: \(error.localizedDescription)")
                    self?.report("“\(entry.name)” could not be attached.", error)
                    return
                }
                self?.entries[id]?.device = device
                log("USB: “\(entry.name)” attached to the virtual machine")
            }
        } catch {
            log("USB: “\(entry.name)” could not be captured: \(error.localizedDescription)")
            report("“\(entry.name)” could not be attached.", error)
        }
    }

    private func report(_ text: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = text
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        start()
        menu.removeAllItems()
        if entries.isEmpty {
            menu.addItem(withTitle: "No USB devices", action: nil, keyEquivalent: "")
            // macOS assigns devices: its menu bar item Virtual Machine Accessories
            // appears when a device is connected while an app listens.
            menu.addItem(
                withTitle: "Connect the device, then choose “Use with Topwork VM”", action: nil, keyEquivalent: "")
            menu.addItem(
                withTitle: "in Virtual Machine Accessories in the menu bar of the Mac", action: nil, keyEquivalent: "")
            return
        }
        for (id, entry) in entries.sorted(by: { $0.value.name < $1.value.name }) {
            let item = menu.addItem(withTitle: entry.name, action: #selector(chosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: id)
            item.state = entry.device == nil ? .off : .on
        }
    }

    @objc private func chosen(_ sender: NSMenuItem) {
        guard let id = (sender.representedObject as? NSNumber)?.uint64Value else { return }
        toggle(id)
    }

    /// Scripted use: `usb` lists the devices in the log, `usb <name part>` attaches or
    /// detaches the first device whose name contains the text.
    func script(_ words: [String]) {
        start()
        let wanted = words.dropFirst().joined(separator: " ").lowercased()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if wanted.isEmpty {
                for entry in self.entries.values {
                    log("USB: device “\(entry.name)” \(entry.device == nil ? "on the Mac" : "attached")")
                }
                log("USB: \(self.entries.count) device(s)")
            } else if let match = self.entries.first(where: { $0.value.name.lowercased().contains(wanted) }) {
                self.toggle(match.key)
            } else {
                log("USB: no device named “\(wanted)”")
            }
        }
    }

    /// Product and vendor names from the I/O Registry, or the identifiers of the device descriptor.
    private static func name(of accessory: AAUSBAccessory) -> String {
        var product: String?
        var vendor: String?
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IORegistryEntryIDMatching(accessory.registryID))
        if service != 0 {
            func property(_ key: String) -> String? {
                (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String)?.trimmingCharacters(in: .whitespaces)
            }
            product = property("USB Product Name") ?? property("kUSBProductString")
            vendor = property("USB Vendor Name") ?? property("kUSBVendorString")
            IOObjectRelease(service)
        }
        if let product, !product.isEmpty {
            if let vendor, !vendor.isEmpty, !product.lowercased().contains(vendor.lowercased()) {
                return "\(vendor) \(product)"
            }
            return product
        }
        let bytes = [UInt8](accessory.deviceDescriptorData)
        guard bytes.count >= 12 else { return "USB device" }
        let vendorID = UInt16(bytes[8]) | UInt16(bytes[9]) << 8
        let productID = UInt16(bytes[10]) | UInt16(bytes[11]) << 8
        return String(format: "USB device %04x:%04x", vendorID, productID)
    }
}

/// What the manager, which is another process than the virtual machine, can know about
/// USB pass-through.
enum USBSupport {
    /// The helper app that runs virtual machines carries the provisioning profile with the
    /// USB entitlement, and macOS is recent enough.
    static var isAvailableInThisBuild: Bool {
        guard #available(macOS 27.0, *) else { return false }
        let profile = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/TopworkVM.app/Contents/embedded.provisionprofile")
        return FileManager.default.fileExists(atPath: profile.path)
    }
}
