import Foundation
import Combine
import IOKit
import IOKit.usb
import IOKit.serial

// MARK: - Device Model

/// Where a device other than a local USB one lives: the hub sharing it and
/// the handle it is addressed by there.  Handle 255 (the reserved value)
/// means "not yet known", as for a device listed from a hub's TXT record
/// before connecting to it.
struct RemoteHubRef: Hashable {
    let hubID: String
    let hubName: String
    var handle: UInt8
    /// From the hub's TXT `kind` key (spec 3.1); nil when unknown, as for a
    /// hub whose session is up while Bonjour has lost sight of it.
    var kind: LinkHubKind? = nil

    /// The word shown in a route label: "via Kitchen (Hub)".
    var routeWord: String { kind == .bridge ? "Bridge" : "Hub" }
}

struct DSPiDevice: Identifiable {
    let serial: String      // IORegistry "USB Serial Number"
    let locationID: UInt32  // IORegistry "locationID" (stable per port)
    /// Set for a device reached through a DSPi Link hub; nil for local USB.
    var hub: RemoteHubRef? = nil
    /// The hub-stored friendly name, when reached through a hub.
    var remoteName: String? = nil
    /// Every way to reach this board, default first, when there is more than
    /// one (plugged in here and also behind a bridge, say).  Empty for a
    /// device with a single route.  Only CompositeTransport fills it.
    var routes: [DSPiDevice] = []
    /// How this entry's end reaches the board: this Mac's own link for a
    /// local entry, the hub's link for a remote one.  nil when not known.
    var link: LinkDeviceLink? = nil
    /// This Mac's Wi-Fi entry for a device another controller holds; the
    /// picker says "In use by <name>" and a hub route to it is preferred.
    var inUseBy: WiFiHolder? = nil
    var id: String { serial }
    var displayName: String {
        guard let hub = hub else { return baseName }
        return "\(baseName) via \(hub.hubName)"
    }
    /// The board's name without any route.
    var baseName: String { remoteName ?? "DSPi (\(serial.suffix(8)))" }
    /// How this entry reaches the board, as listed in the picker's submenu.
    var routeLabel: String {
        guard let hub = hub else {
            switch link {
            case .wifi: return "via Wi-Fi"
            case .ble: return "via Bluetooth"
            default: return "via USB (Direct)"
            }
        }
        return "via \(hub.hubName) (\(hub.routeWord))"
    }
    /// Identifies the route, not the board: "local" or the hub id.
    var routeID: String { hub?.hubID ?? "local" }
    var hasMultipleRoutes: Bool { routes.count > 1 }
    var isRemote: Bool { hub != nil }
}

extension DSPiDevice: Hashable {
    static func == (lhs: DSPiDevice, rhs: DSPiDevice) -> Bool {
        lhs.serial == rhs.serial
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(serial)
    }
}

// MARK: - Global C-Convention Callbacks

// Triggered when a matching device is plugged in (or found at startup)
private func handleDeviceMatched(refCon: UnsafeMutableRawPointer?, iterator: io_iterator_t) {
    guard let refCon = refCon else { return }
    let device = Unmanaged<USBDevice>.fromOpaque(refCon).takeUnretainedValue()
    device.onMatched(iterator: iterator)
}

// Triggered when the specific device we are monitoring is unplugged
private func handleDeviceTerminated(refCon: UnsafeMutableRawPointer?, iterator: io_iterator_t) {
    guard let refCon = refCon else { return }
    let device = Unmanaged<USBDevice>.fromOpaque(refCon).takeUnretainedValue()
    device.onTerminated(iterator: iterator)
}

/// IOKit's USB-family error macros are not imported into Swift.  These are
/// kIOUSBPipeStalled, iokit_usb_err(0x4f), the STALL the firmware answers
/// unknown or rejected commands with (seen on hardware, 2026-11-17), its
/// IOUSBHost-family twin, and iokit_usb_err(0x51), the timeout
/// DeviceRequestTO reports.
private let kIOUSBPipeStalledValue: IOReturn = IOReturn(bitPattern: 0xe000404f)
private let kUSBHostPipeStalledValue: IOReturn = IOReturn(bitPattern: 0xe0005000)
private let kIOUSBTransactionTimeoutValue: IOReturn = IOReturn(bitPattern: 0xe0004051)

class USBDevice: ObservableObject {
    typealias DeviceInterface = IOUSBDeviceInterface500
    typealias DeviceInterfacePtr = UnsafeMutablePointer<UnsafeMutablePointer<DeviceInterface>?>?

    private var deviceInterface: DeviceInterfacePtr = nil
    private let vendorID: UInt16 = 0x2e8b
    private let productID: UInt16 = 0xfeaa

    // Serial queue for thread-safe IOKit operations
    private let serialQueue = DispatchQueue(label: "com.foxdac.usb.serial")

    // Notification Resources
    private var notificationPort: IONotificationPortRef?
    private var matchedIterator: io_iterator_t = 0
    private var terminatedIterator: io_iterator_t = 0

    @Published var isConnected: Bool = false
    @Published var errorMessage: String?
    @Published var availableDevices: [DSPiDevice] = []
    @Published var selectedDevice: DSPiDevice? = nil

    /// The USB host is session 1 on its own link; a DSPi Link hub hands out
    /// higher ids to its sessions.
    let session: LinkSessionID = 1

    /// Notification stream from EP 0x83, shared by every subscriber (view
    /// model, monitor window, hub).  The reader starts on every successful
    /// device open and stops when the device closes.
    let notifications = NotificationFanout()
    private lazy var notificationReader = USBNotificationReader(usb: self, fanout: notifications)
    var notificationReaderError: String? { notificationReader.lastError }

    // UUID Constants
    private let kIOUSBDeviceUserClientTypeID_UUID = CFUUIDGetConstantUUIDWithBytes(nil,
                                                                                   0x9d, 0xc7, 0xb7, 0x80, 0x9e, 0xc0, 0x11, 0xd4,
                                                                                   0xa5, 0x4f, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61)

    private let kIOCFPlugInInterfaceID_UUID = CFUUIDGetConstantUUIDWithBytes(nil,
                                                                             0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4,
                                                                             0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F)

    private let kIOUSBDeviceInterfaceID500_UUID = CFUUIDGetConstantUUIDWithBytes(nil,
                                                                                 0x5c, 0x81, 0x87, 0xd0, 0x9e, 0xf3, 0x11, 0xd4,
                                                                                 0x8b, 0x45, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61)

    // kIOUSBInterfaceUserClientTypeID — 2d9786c6-9ef3-11d4-ad51-000a27052861
    private let kIOUSBInterfaceUserClientTypeID_UUID = CFUUIDGetConstantUUIDWithBytes(nil,
                                                                                      0x2d, 0x97, 0x86, 0xc6, 0x9e, 0xf3, 0x11, 0xd4,
                                                                                      0xad, 0x51, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61)

    // kIOUSBInterfaceInterfaceID500 — 6C0D38C3-B093-4EA7-809B-09FB5DDDAC16
    private let kIOUSBInterfaceInterfaceID500_UUID = CFUUIDGetConstantUUIDWithBytes(nil,
                                                                                     0x6c, 0x0d, 0x38, 0xc3, 0xb0, 0x93, 0x4e, 0xa7,
                                                                                     0x80, 0x9b, 0x09, 0xfb, 0x5d, 0xdd, 0xac, 0x16)

    /// - Parameter startMonitoring: false gives an inert instance that never
    ///   scans or opens hardware.  Tests that need a USBDevice only as a
    ///   dependency use it, so they do not steal the one real device from the
    ///   app's own instance (exclusive access) while a board is plugged in.
    init(startMonitoring: Bool = true) {
        // Just setting up monitoring triggers the initial scan automatically
        if startMonitoring && !Self.hardwareDisabled { setupMonitoring() }
    }

    /// True under XCTest unless `defaults write -g DSPiAllowHardware -bool YES`
    /// opts in, and whenever DSPI_NO_HARDWARE=1.  Then no board is opened and
    /// no network feature starts.  The env check is the only reliable signal:
    /// the scheme's test action does not forward TEST_RUNNER_ variables.
    static let hardwareDisabled: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["DSPI_NO_HARDWARE"] == "1" { return true }
        let underTest = env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil || NSClassFromString("XCTestCase") != nil
        guard underTest else { return false }
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        return (global?["DSPiAllowHardware"] as? Bool) != true
    }()

    /// Whether this instance ever started IOKit monitoring; tests assert it.
    private(set) var isMonitoring = false

    deinit {
        if let port = notificationPort {
            IONotificationPortDestroy(port)
        }
        if matchedIterator != 0 { IOObjectRelease(matchedIterator) }
        if terminatedIterator != 0 { IOObjectRelease(terminatedIterator) }
    }

    // MARK: - IORegistry Property Readers

    private func readSerialNumber(from service: io_service_t) -> String? {
        guard let cf = IORegistryEntryCreateCFProperty(service, "USB Serial Number" as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return cf.takeRetainedValue() as? String
    }

    private func readLocationID(from service: io_service_t) -> UInt32? {
        guard let cf = IORegistryEntryCreateCFProperty(service, "locationID" as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return (cf.takeRetainedValue() as? NSNumber)?.uint32Value
    }

    // MARK: - Connection Generation

    /// Monotonic counter bumped on every device open and close. Control
    /// transfers capture it when the caller invokes them and re-check it when
    /// their block actually runs on `serialQueue`, so a command issued while
    /// device A was selected is dropped instead of being delivered to a
    /// different device that was opened in the meantime (e.g. the auto-switch
    /// to a surviving device when the selected one is unplugged).
    private var connectionGeneration: UInt64 = 0
    private let generationLock = NSLock()

    /// Current connection generation (thread-safe snapshot).
    var generation: UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return connectionGeneration
    }

    private func bumpGeneration() {
        generationLock.lock()
        connectionGeneration &+= 1
        protocolStore = .unknown
        commandStore = nil
        generationLock.unlock()
        DispatchQueue.main.async { self.deviceProtocol = .unknown }
    }

    // MARK: - Protocol State

    /// What the probe found on the current connection.  Belongs to one
    /// generation: every open and close resets it, so a new board starts
    /// unprobed and the gate keeps paged requests off it until the probe runs.
    private var protocolStore: DeviceProtocolState = .unknown
    /// SYS.PAGE_COMMANDS of the current connection, read once the probe has
    /// shown it paged.  Reset with the protocol state.
    private var commandStore: DeviceCommandSet?

    /// Main-thread copy of `protocolStore` for the UI.
    @Published private(set) var deviceProtocol: DeviceProtocolState = .unknown

    /// The old 1.1.6 ENTER_BOOTLOADER (0xF0, an IN transfer answering 01, then
    /// a reboot into the USB drive), sent only to a board classified legacy
    /// on this connection and bound to that connection.  A timeout or a dead
    /// link can mean the board rebooted before its answer got out.
    func enterLegacyBootloader() -> LinkStatus {
        generationLock.lock()
        let classified = connectionGeneration, state = protocolStore
        generationLock.unlock()
        guard state.isLegacy else { return .unsupported }
        switch getControlResult(request: LegacyOpcode.enterBootloader, value: 0, index: 2,
                                length: 1, generation: classified) {
        case .success: return .ok
        case .failure(let status): return status
        }
    }

    /// Whether the open board implements `command`; nil when not known.
    func implements(_ command: VendorCommand, set: Bool) -> Bool? {
        generationLock.lock(); defer { generationLock.unlock() }
        return commandStore?.implements(command, set: set)
    }

    /// Thread-safe snapshot of the current connection's protocol.
    var protocolState: DeviceProtocolState { currentProtocol }

    private var currentProtocol: DeviceProtocolState {
        generationLock.lock(); defer { generationLock.unlock() }
        return protocolStore
    }

    /// A board that has just re-enumerated (after a flash, say) may not answer
    /// at once.  Short, about 1.5 s in all; the hub keeps probing after that.
    private static let openProbeDelays: [TimeInterval] = [0, 0.1, 0.2, 0.4, 0.8]

    private func probeAfterOpen(generation openedGeneration: UInt64) {
        for delay in Self.openProbeDelays {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            guard generation == openedGeneration else { return }
            if probeProtocol() != .notReady { return }
        }
    }

    /// Probe the open board and record what it speaks for this connection.
    /// Blocking; call off the main thread.  `.notReady` records nothing, so
    /// the next attempt starts from the probe again.
    func probeProtocol() -> ProtocolProbe.Outcome {
        let probedGeneration = generation
        let outcome = ProtocolProbe.run { request, index, length in
            self.getControlResult(request: request, value: 0, index: index, length: length)
        }
        let state: DeviceProtocolState
        switch outcome {
        case .paged(let major, let minor): state = .paged(major: major, minor: minor)
        case .unsupported(let major): state = .unsupported(major: major)
        case .legacy(let reply):
            guard let parsed = FirmwareVersion.fromPlatformReply([UInt8](reply)) else { return .notReady }
            state = .legacy(parsed.version)
        case .notReady: return outcome
        }
        generationLock.lock()
        let current = connectionGeneration == probedGeneration
        if current { protocolStore = state }
        let needCommands = current && state.isPaged && commandStore == nil
        generationLock.unlock()
        if needCommands {
            let commands = DeviceCommandSet.read { page in
                self.getControlResult(request: VC.SYS.PAGE_COMMANDS.number, value: page,
                                      index: VC.SYS.PAGE_COMMANDS.usbIndex, length: 64,
                                      generation: probedGeneration)
            }
            generationLock.lock()
            if connectionGeneration == probedGeneration { commandStore = commands }
            generationLock.unlock()
        }
        if current {
            DispatchQueue.main.async {
                if self.generation == probedGeneration { self.deviceProtocol = state }
            }
        }
        return current ? outcome : .notReady
    }

    // MARK: - Device Open/Close Helpers

    /// Opens a USB device from its IOKit service. Returns `kIOReturnSuccess` on
    /// success, otherwise the failing IOKit status.
    /// Does NOT release the service — caller is responsible.
    private func openDevice(service: io_service_t) -> IOReturn {
        if Self.hardwareDisabled { return kIOReturnNotPermitted }
        var score: Int32 = 0
        var interface: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?

        let plugInResult = IOCreatePlugInInterfaceForService(
            service,
            kIOUSBDeviceUserClientTypeID_UUID,
            kIOCFPlugInInterfaceID_UUID,
            &interface,
            &score
        )

        guard plugInResult == kIOReturnSuccess, let interface = interface else {
            return plugInResult == kIOReturnSuccess ? kIOReturnNoResources : plugInResult
        }

        var tempDeviceInterface: UnsafeMutableRawPointer? = nil
        let res = interface.pointee!.pointee.QueryInterface(
            interface,
            CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID500_UUID),
            &tempDeviceInterface
        )

        _ = interface.pointee!.pointee.Release(interface)

        guard res == kIOReturnSuccess else { return res }

        let devPtr = tempDeviceInterface?.assumingMemoryBound(to: UnsafeMutablePointer<DeviceInterface>?.self)
        guard let dev = devPtr else { return kIOReturnNoResources }

        let openRes = dev.pointee!.pointee.USBDeviceOpen(dev)
        if openRes == kIOReturnSuccess {
            self.deviceInterface = devPtr
            bumpGeneration()
        } else {
            // Release the handle we just created; retries build a fresh one,
            // and leaking it here would pile up an interface per attempt.
            _ = dev.pointee!.pointee.Release(dev)
        }
        return openRes
    }

    /// Delays between open attempts, in seconds. IOKit publishes the device
    /// service before the composite driver has opened it to set the
    /// configuration, so a device-level open right after enumeration can
    /// transiently fail (typically `kIOReturnExclusiveAccess`). This is most
    /// visible on the re-enumeration that follows a firmware flash, where the
    /// device is also still initialising. Without retries that single failure
    /// is permanent - nothing else ever attempts a connect.
    private static let openRetryDelays: [TimeInterval] = [0.1, 0.2, 0.4, 0.8, 1.0]

    /// Opens `service` on `serialQueue`, retrying with backoff, and publishes
    /// the resulting connection state. Takes ownership of `service`: it is
    /// released once the attempt sequence finishes.
    /// Must be called on `serialQueue`.
    private func openWithRetry(service: io_service_t, device: DSPiDevice, attempt: Int = 0) {
        let result = openDevice(service: service)

        if result == kIOReturnSuccess {
            IOObjectRelease(service)
            let openedGeneration = generation
            // Probe before announcing the connection, so nothing that reacts to
            // isConnected meets a board whose protocol is unknown: the gate would
            // refuse its first reads and it would take the link for dead.  Off
            // `serialQueue`, which the probe's own transfers need.
            DispatchQueue.global(qos: .userInitiated).async {
                self.probeAfterOpen(generation: openedGeneration)
                DispatchQueue.main.async {
                    guard self.generation == openedGeneration else { return }
                    // Attach the notification reader before publishing, so a
                    // subscriber reacting to isConnected already has a live stream.
                    self.notificationReader.start()
                    self.selectedDevice = device
                    self.isConnected = true
                    self.errorMessage = nil
                }
            }
            return
        }

        if attempt < USBDevice.openRetryDelays.count {
            // asyncAfter rather than sleeping: serialQueue also serves the
            // synchronous control reads, so blocking it would stall the UI.
            serialQueue.asyncAfter(deadline: .now() + USBDevice.openRetryDelays[attempt]) { [weak self] in
                guard let self = self else {
                    IOObjectRelease(service)
                    return
                }
                // Another path (user switch, a later match) got a device open
                // while we were waiting - abandon rather than steal it.
                guard self.deviceInterface == nil else {
                    IOObjectRelease(service)
                    return
                }
                self.openWithRetry(service: service, device: device, attempt: attempt + 1)
            }
            return
        }

        IOObjectRelease(service)
        DispatchQueue.main.async {
            self.isConnected = false
            self.errorMessage = result == kIOReturnExclusiveAccess
                ? "Device busy (another app has it open)"
                : "Could not open device"
        }
    }

    /// Closes the current device interface without updating published state.
    private func closeDevice() {
        notificationReader.stop()
        if let dev = self.deviceInterface {
            _ = dev.pointee!.pointee.USBDeviceClose(dev)
            _ = dev.pointee!.pointee.Release(dev)
            self.deviceInterface = nil
            bumpGeneration()
        }
    }

    /// Scan currently connected DSPi devices and return their serial numbers.
    private func scanAvailableSerials() -> Set<String> {
        var serials = Set<String>()
        if Self.hardwareDisabled { return serials }
        guard let matchingDict = IOServiceMatching(kIOUSBDeviceClassName) as? NSMutableDictionary else { return serials }
        matchingDict[kUSBVendorID] = NSNumber(value: vendorID)
        matchingDict[kUSBProductID] = NSNumber(value: productID)

        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMasterPortDefault, matchingDict as CFDictionary, &iterator)
        guard kr == KERN_SUCCESS else { return serials }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            if let serial = readSerialNumber(from: service) {
                serials.insert(serial)
            }
            IOObjectRelease(service)
        }
        return serials
    }

    // MARK: - Monitoring Setup

    private func setupMonitoring() {
        // reconnect() lands here too, not only init.
        guard !Self.hardwareDisabled else { return }
        isMonitoring = true
        serialQueue.async {
            // 1. Clean up old port if exists
            if let port = self.notificationPort {
                IONotificationPortDestroy(port)
                self.notificationPort = nil
            }

            // 2. Create new Notification Port
            guard let notifyPort = IONotificationPortCreate(kIOMasterPortDefault) else { return }
            self.notificationPort = notifyPort

            // 3. Add to RunLoop
            if let runLoopSource = IONotificationPortGetRunLoopSource(notifyPort)?.takeUnretainedValue() {
                CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
            }

            // 4. Define Matching Dictionary
            guard let matchingDict = IOServiceMatching(kIOUSBDeviceClassName) as? NSMutableDictionary else { return }
            matchingDict[kUSBVendorID] = NSNumber(value: self.vendorID)
            matchingDict[kUSBProductID] = NSNumber(value: self.productID)

            let selfPtr = Unmanaged.passUnretained(self).toOpaque()

            // 5. Register for Match (Connection/Startup)
            // Note: Retain matchingDict because IOServiceAddMatchingNotification consumes a reference
            let matchDictRef = matchingDict.copy() as! CFDictionary
            IOServiceAddMatchingNotification(
                notifyPort,
                kIOMatchedNotification,
                matchDictRef,
                handleDeviceMatched,
                selfPtr,
                &self.matchedIterator
            )

            // 6. Register for Termination (Disconnection)
            let termDictRef = matchingDict.copy() as! CFDictionary
            IOServiceAddMatchingNotification(
                notifyPort,
                kIOTerminatedNotification,
                termDictRef,
                handleDeviceTerminated,
                selfPtr,
                &self.terminatedIterator
            )

            // 7. Clear device list (will be repopulated by onMatched)
            DispatchQueue.main.async { self.availableDevices = [] }

            // 8. Prime the iterators to handle existing devices
            self.onMatched(iterator: self.matchedIterator)

            // Note: terminatedIterator is usually empty at start, but we must "drain" it to arm it.
            self.consumeIterator(self.terminatedIterator)
        }
    }

    // Just drain an iterator without action (helper)
    private func consumeIterator(_ iterator: io_iterator_t) {
        while IOIteratorNext(iterator) != 0 {}
    }

    // MARK: - Event Handlers

    fileprivate func onMatched(iterator: io_iterator_t) {
        var newDevices: [DSPiDevice] = []
        // Retain service handles for devices we may auto-connect to,
        // so we can open them directly without a second IOKit scan.
        var serviceForSerial: [String: io_service_t] = [:]

        while case let service = IOIteratorNext(iterator), service != 0 {
            guard let serial = readSerialNumber(from: service) else {
                IOObjectRelease(service)
                continue
            }
            let locationID = readLocationID(from: service) ?? 0
            newDevices.append(DSPiDevice(serial: serial, locationID: locationID))
            // Keep the service alive (caller will release after auto-connect decision)
            serviceForSerial[serial] = service
        }

        guard !newDevices.isEmpty else { return }

        DispatchQueue.main.async {
            // Add new devices, avoiding duplicates
            for device in newDevices {
                if !self.availableDevices.contains(where: { $0.serial == device.serial }) {
                    self.availableDevices.append(device)
                }
            }

            // Auto-connect logic — open directly from the retained service handle
            var deviceToConnect: DSPiDevice?
            if self.selectedDevice == nil {
                // Connect to a device from this batch: we hold its service
                // handle, whereas availableDevices[0] can be an older entry we
                // have no handle for, which silently skipped the connect and
                // left the picker showing a device we never opened.
                deviceToConnect = newDevices.first(where: { serviceForSerial[$0.serial] != nil })
            } else if let selected = self.selectedDevice,
                      let rematched = newDevices.first(where: { $0.serial == selected.serial }),
                      self.deviceInterface == nil || rematched.locationID == selected.locationID {
                // A match is a *new* instance of the device, so any handle we
                // still hold for it belongs to the dead one (a termination we
                // haven't processed yet) - reopen instead of sitting on it.
                // The locationID check keeps a same-serial unit on another
                // port from stealing a healthy connection.
                deviceToConnect = rematched
            }

            if let device = deviceToConnect, let service = serviceForSerial[device.serial] {
                // Release every service except the one handed to openWithRetry,
                // which owns it until its retry sequence finishes.
                for (serial, svc) in serviceForSerial where serial != device.serial {
                    IOObjectRelease(svc)
                }
                self.serialQueue.async {
                    self.closeDevice()
                    self.openWithRetry(service: service, device: device)
                }
            } else {
                // No auto-connect — release all retained services
                for (_, svc) in serviceForSerial { IOObjectRelease(svc) }
            }
        }
    }

    fileprivate func onTerminated(iterator: io_iterator_t) {
        var terminatedSerials: [String] = []
        var hasUnreadable = false

        while case let service = IOIteratorNext(iterator), service != 0 {
            if let serial = readSerialNumber(from: service) {
                terminatedSerials.append(serial)
            } else {
                hasUnreadable = true
            }
            IOObjectRelease(service)
        }

        // If serial was unreadable (device yanked), diff against fresh scan
        let currentSerials = hasUnreadable ? scanAvailableSerials() : nil

        DispatchQueue.main.async {
            if let currentSerials = currentSerials {
                // Remove devices not found in fresh scan
                self.availableDevices.removeAll { !currentSerials.contains($0.serial) }
            } else {
                self.availableDevices.removeAll { terminatedSerials.contains($0.serial) }
            }

            // Check if selected device was removed.
            //
            // We treat the selected device as terminated whenever it's no
            // longer in `availableDevices`, regardless of whether *this*
            // callback's batch contained its serial.  This catches the race
            // where two devices are unplugged near-simultaneously and IOKit
            // delivers two separate `onTerminated` callbacks: the first
            // removes the selected device A and dispatches a switch to B,
            // and the second removes B before the switch lands.  Without
            // this broader check the second callback would see selected==A
            // (the in-flight switch hasn't updated it yet) and A wouldn't
            // be in *its* terminatedSerials, so wasTerminated would be
            // false and the user would end up stuck on dead A with C
            // unselected.
            if let selected = self.selectedDevice {
                let wasTerminated = terminatedSerials.contains(selected.serial) ||
                    !self.availableDevices.contains(where: { $0.serial == selected.serial })

                if wasTerminated {
                    self.serialQueue.sync {
                        self.closeDevice()
                    }
                    self.isConnected = false
                    self.errorMessage = "Device Removed"
                    // Don't clear selectedDevice — allows auto-reconnect on re-plug.

                    // If another DSPi is still connected, automatically switch
                    // to it so the user isn't stranded on a phantom selection
                    // with a disabled dropdown (count==1 hides the picker
                    // affordance, leaving them unable to pick the survivor).
                    if let next = self.availableDevices.first {
                        self.selectDevice(next)
                    }
                }
            }

            // Clear selectedDevice if all devices are gone
            if self.availableDevices.isEmpty {
                self.selectedDevice = nil
            }
        }
    }

    // MARK: - Device Selection

    func selectDevice(_ device: DSPiDevice) {
        serialQueue.async {
            // Close current device if open
            self.closeDevice()

            // Find matching device by serial
            guard let matchingDict = IOServiceMatching(kIOUSBDeviceClassName) as? NSMutableDictionary else {
                DispatchQueue.main.async {
                    self.isConnected = false
                    self.errorMessage = "Could not find device"
                }
                return
            }
            matchingDict[kUSBVendorID] = NSNumber(value: self.vendorID)
            matchingDict[kUSBProductID] = NSNumber(value: self.productID)

            var iterator: io_iterator_t = 0
            let kr = IOServiceGetMatchingServices(kIOMasterPortDefault, matchingDict as CFDictionary, &iterator)
            guard kr == KERN_SUCCESS else {
                DispatchQueue.main.async {
                    self.isConnected = false
                    self.errorMessage = "Could not find device"
                }
                return
            }
            defer { IOObjectRelease(iterator) }

            // Collect serial matches, preferring the one at the expected USB
            // location. Serials are normally unique, but units flashed with a
            // duplicate/default serial would otherwise collapse onto whichever
            // service the iterator yields first.
            var chosen: io_service_t = 0
            var fallback: io_service_t = 0
            while case let service = IOIteratorNext(iterator), service != 0 {
                guard self.readSerialNumber(from: service) == device.serial else {
                    IOObjectRelease(service)
                    continue
                }
                if self.readLocationID(from: service) == device.locationID {
                    chosen = service
                    break
                }
                if fallback == 0 {
                    fallback = service
                } else {
                    IOObjectRelease(service)
                }
            }
            if chosen == 0 {
                chosen = fallback
            } else if fallback != 0 {
                IOObjectRelease(fallback)
            }

            if chosen != 0 {
                // openWithRetry takes ownership of `chosen` and publishes the
                // connection state once it succeeds or exhausts its attempts.
                self.openWithRetry(service: chosen, device: device)
                return
            }

            // Device not found in scan
            DispatchQueue.main.async {
                self.isConnected = false
                self.errorMessage = "Device not found"
            }
        }
    }

    // MARK: - Connection Management

    func disconnect() {
        serialQueue.sync {
            closeDevice()
        }
        DispatchQueue.main.async {
            self.isConnected = false
        }
    }

    /// Disconnect and rescan for devices.
    func reconnect() {
        disconnect()
        setupMonitoring()
    }

    // MARK: - Control Transfers

    // Every transfer binds to the connection that was open when the caller
    // issued it: if a switch (close/open) intervenes before its block runs on
    // `serialQueue`, it fails instead of reaching a different board.

    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {
        let expectedGeneration = generation
        serialQueue.async {
            _ = self.performSet(request: request, value: value, index: index, data: data,
                                generation: expectedGeneration, wantsReason: false)
        }
    }

    func getControlRequest(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Data? {
        if case .success(let data) = getControlResult(request: request, value: value, index: index, length: length) {
            return data
        }
        return nil
    }

    /// Synchronous SET that reports the outcome, for the Link hub, which runs
    /// it on the router's own queue.  `.ok` certifies dispatch, not apply.
    /// `generation` binds it to one connection (the hub's attached board);
    /// nil means whichever is open now.
    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           generation boundGeneration: UInt64? = nil) -> LinkStatus {
        let expectedGeneration = boundGeneration ?? generation
        return serialQueue.sync {
            performSet(request: request, value: value, index: index, data: data,
                       generation: expectedGeneration, wantsReason: true)
        }
    }

    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        let expectedGeneration = generation
        serialQueue.async {
            completion(self.performSet(request: request, value: value, index: index, data: data,
                                       generation: expectedGeneration, wantsReason: true))
        }
    }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        getControlResult(request: request, value: value, index: index, length: length, generation: generation)
    }

    /// GET bound to one connection: it fails rather than reach a board opened
    /// after `expectedGeneration`.
    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16,
                          generation expectedGeneration: UInt64) -> Result<Data, LinkStatus> {
        serialQueue.sync {
            guard expectedGeneration == self.generation, let dev = self.deviceInterface else {
                return .failure(.noDevice)
            }
            guard ProtocolGate.admits(request: request, index: index, isGet: true, state: self.currentProtocol) else {
                return .failure(ProtocolGate.refusal(state: self.currentProtocol))
            }
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: max(Int(length), 1), alignment: 1)
            defer { buffer.deallocate() }
            let (result, done) = Self.transfer(dev, requestType: 0xC1, request: request, value: value,
                                               index: index, length: length, buffer: buffer)
            if result == kIOReturnSuccess { return .success(Data(bytes: buffer, count: done)) }
            let status = Self.status(for: result)
            guard status == .error else { return .failure(status) }
            return .failure(self.refusalReason(dev, request: request, index: index, value: value, isGet: true))
        }
    }

    /// Runs on `serialQueue`.
    private func performSet(request: UInt8, value: UInt16, index: UInt16, data: Data,
                            generation expectedGeneration: UInt64, wantsReason: Bool) -> LinkStatus {
        guard expectedGeneration == generation, let dev = deviceInterface else { return .noDevice }
        guard ProtocolGate.admits(request: request, index: index, isGet: false, state: currentProtocol) else {
            return ProtocolGate.refusal(state: currentProtocol)
        }
        var mutable = data
        let result: IOReturn = mutable.withUnsafeMutableBytes { raw in
            Self.transfer(dev, requestType: 0x41, request: request, value: value, index: index,
                          length: UInt16(data.count), buffer: raw.baseAddress).0
        }
        if result == kIOReturnSuccess { return .ok }
        let status = Self.status(for: result)
        guard status == .error, wantsReason else { return status }
        return refusalReason(dev, request: request, index: index, value: value, isGet: false)
    }

    /// Why a paged request was STALLed, from SYS.LAST_RESULT read in the same
    /// `serialQueue` block, so no other request of ours can land in between.
    /// Only paged requests to a paged board have a record; anything else, or a
    /// record that names some other program's request, is `.error`.
    private func refusalReason(_ dev: DeviceInterfacePtr, request: UInt8, index: UInt16,
                               value: UInt16, isGet: Bool) -> LinkStatus {
        guard index >> 8 != 0, currentProtocol.isPaged else { return .error }
        let cmd = VC.SYS.LAST_RESULT
        var reply = [UInt8](repeating: 0, count: Int(VendorLastResult.length))
        let (result, done) = reply.withUnsafeMutableBytes { raw in
            Self.transfer(dev, requestType: 0xC1, request: cmd.number, value: 0, index: cmd.usbIndex,
                          length: VendorLastResult.length, buffer: raw.baseAddress)
        }
        guard result == kIOReturnSuccess else { return .error }
        return VendorLastResult.status(from: Data(reply.prefix(done)), request: request,
                                       index: index, value: value, isGet: isGet)
    }

    /// Bounded so a wedged device cannot hold `serialQueue`, and with it every
    /// other request, for good.  Comfortably longer than a flash-busy window.
    private static let transferTimeoutMs: UInt32 = 1500

    private static func transfer(_ dev: DeviceInterfacePtr, requestType: UInt8, request: UInt8,
                                 value: UInt16, index: UInt16, length: UInt16,
                                 buffer: UnsafeMutableRawPointer?) -> (IOReturn, Int) {
        var req = IOUSBDevRequestTO(bmRequestType: requestType, bRequest: request, wValue: value,
                                    wIndex: index, wLength: length, pData: buffer, wLenDone: 0,
                                    noDataTimeout: transferTimeoutMs, completionTimeout: transferTimeoutMs)
        let result = dev!.pointee!.pointee.DeviceRequestTO(dev, &req)
        return (result, Int(req.wLenDone))
    }

    /// Only a real STALL is `.error`: the probe takes `.error` to mean "this
    /// board refused the request", so a timeout or an unexpected IOKit failure
    /// must never look like one.  Unknown failures count as transient.
    static func status(for result: IOReturn) -> LinkStatus {
        switch result {
        case kIOReturnSuccess: return .ok
        case kIOUSBPipeStalledValue, kUSBHostPipeStalledValue: return .error
        case kIOReturnTimeout, kIOUSBTransactionTimeoutValue: return .timeout
        case kIOReturnNoDevice, kIOReturnNotResponding, kIOReturnNotAttached: return .noDevice
        default: return .timeout
        }
    }

    // MARK: - Interface-level Access (for interrupt endpoints)

    typealias InterfaceInterface = IOUSBInterfaceInterface500
    typealias InterfaceInterfacePtr = UnsafeMutablePointer<UnsafeMutablePointer<InterfaceInterface>?>

    /// Find and open the vendor interface (class 0xFF) on the currently-open
    /// device.  The interrupt IN endpoint (EP 0x83) for notifications lives
    /// on this interface.
    ///
    /// Returns an opened interface handle the caller is responsible for
    /// closing via `USBInterfaceClose` + `Release`.  The interface is
    /// independent of the device handle held by `deviceInterface`; closing
    /// the device does NOT implicitly close the interface, and vice versa.
    func openVendorInterface() -> InterfaceInterfacePtr? {
        return serialQueue.sync { [self] in
            guard let dev = deviceInterface else { return nil }

            var request = IOUSBFindInterfaceRequest(
                bInterfaceClass: 0xFF,
                bInterfaceSubClass: UInt16(kIOUSBFindInterfaceDontCare),
                bInterfaceProtocol: UInt16(kIOUSBFindInterfaceDontCare),
                bAlternateSetting: UInt16(kIOUSBFindInterfaceDontCare)
            )

            var iterator: io_iterator_t = 0
            let res = dev.pointee!.pointee.CreateInterfaceIterator(dev, &request, &iterator)
            guard res == kIOReturnSuccess else { return nil }
            defer { IOObjectRelease(iterator) }

            let service = IOIteratorNext(iterator)
            guard service != 0 else { return nil }
            defer { IOObjectRelease(service) }

            var score: Int32 = 0
            var plugin: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
            let plugInResult = IOCreatePlugInInterfaceForService(
                service,
                kIOUSBInterfaceUserClientTypeID_UUID,
                kIOCFPlugInInterfaceID_UUID,
                &plugin,
                &score
            )
            guard plugInResult == kIOReturnSuccess, let plugin = plugin else { return nil }

            var tempPtr: UnsafeMutableRawPointer?
            let qiRes = plugin.pointee!.pointee.QueryInterface(
                plugin,
                CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID500_UUID),
                &tempPtr
            )
            _ = plugin.pointee!.pointee.Release(plugin)

            guard qiRes == kIOReturnSuccess, let tempPtr = tempPtr else { return nil }

            let interfacePtr = tempPtr.assumingMemoryBound(to: UnsafeMutablePointer<InterfaceInterface>?.self)

            let openRes = interfacePtr.pointee!.pointee.USBInterfaceOpen(interfacePtr)
            if openRes != kIOReturnSuccess {
                _ = interfacePtr.pointee!.pointee.Release(interfacePtr)
                return nil
            }
            return interfacePtr
        }
    }
}

// MARK: - DeviceTransport

extension USBDevice: DeviceTransport {
    var isConnectedPublisher: AnyPublisher<Bool, Never> { $isConnected.eraseToAnyPublisher() }
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { $availableDevices.eraseToAnyPublisher() }
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { $selectedDevice.eraseToAnyPublisher() }
    var errorMessagePublisher: AnyPublisher<String?, Never> { $errorMessage.eraseToAnyPublisher() }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { $deviceProtocol.eraseToAnyPublisher() }

    func markDisconnected() {
        DispatchQueue.main.async { self.isConnected = false }
    }

    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
        notifications.add(handler)
    }

    /// Driven directly, with no hub, there is no other session to lock out.
    func acquireDeviceLock(reason: String, timeout: TimeInterval) -> Bool { true }
    func releaseDeviceLock() {}
}
