//
//  HubTransport.swift
//  DSPi Console
//
//  A DeviceTransport backed by a LinkHub session, so the local Console UI
//  drives its device as an ordinary hub session, the same path a remote client
//  uses.  Commands go through the hub's router; "connected" means the hub has
//  a router for the device, not merely that USB opened it; device lists and
//  selection mirror USBDevice plus the adopted devices reachable over Wi-Fi.
//  See networking_plan.md Phase 1 and DSPi-Link spec 9.1.2.
//

import Foundation
import Combine

final class HubTransport: DeviceTransport, ObservableObject {
    private let hub: LinkHub
    private let usb: USBDevice
    private let localSession: LinkHubSession
    private let notifyFanout = NotificationFanout()

    /// The local UI is always session 1.
    var session: LinkSessionID { localSession.id }
    /// USB's generation plus a count of attachment changes, so a swap between
    /// USB and Wi-Fi under the same device also retires work queued for it.
    var generation: UInt64 {
        epochLock.lock(); defer { epochLock.unlock() }
        return (attachmentEpoch << 40) &+ usb.generation
    }
    private var attachmentEpoch: UInt64 = 0
    private let epochLock = NSLock()

    /// Longest a synchronous GET waits for the router.  The router bounds each
    /// command itself (2 s, bulk 5 s) and answers every one it is handed, so
    /// this is only a last line of defence against a wedged poll queue; it is
    /// well past any legitimate queue depth.
    var syncWaitTimeout: TimeInterval = 10

    init(hub: LinkHub, usb: USBDevice) {
        self.hub = hub
        self.usb = usb
        self.localSession = hub.openSession(role: .admin, id: LinkHub.localSessionID)

        // Every relayed notification arrives with the hub's session attribution
        // and is re-published on this transport's fanout for the view model
        // and the monitor window.
        localSession.onNotify = { [weak self] frame in
            self?.notifyFanout.publish(LinkNotification(packet: frame.packet,
                                                        origin: frame.origin,
                                                        receivedAt: Date()))
        }
        // A RESYNC means the relay dropped frames for us, or the device came
        // back.  The view model already re-reads everything on
        // BULK_INVALIDATED, so a synthetic one is the whole recovery.
        localSession.onResync = { [weak self] _ in
            self?.notifyFanout.publish(LinkNotification(packet: Self.syntheticBulkInvalidated,
                                                        origin: 0, receivedAt: Date()))
        }
        followSources()
    }

    /// v2 BULK_INVALIDATED with source UNKNOWN (0): version, event, flags, seq,
    /// source, reserved x3.
    private static let syntheticBulkInvalidated = Data([0x02, 0x03, 0, 0, 0, 0, 0, 0])

    // MARK: - Connection state

    var isConnected: Bool { hub.isDeviceAttached }
    var isConnectedPublisher: AnyPublisher<Bool, Never> { hub.isDeviceAttachedPublisher }

    /// USB devices plus adopted devices reachable over Wi-Fi, one entry per
    /// serial, USB first.  The selection follows a device the hub holds over
    /// Wi-Fi, so a failover keeps the same serial selected.
    var availableDevices: [DSPiDevice] { devicesSubject.value }
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { devicesSubject.eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? { selectedSubject.value }
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { selectedSubject.eraseToAnyPublisher() }
    var errorMessage: String? { errorSubject.value }
    var errorMessagePublisher: AnyPublisher<String?, Never> { errorSubject.eraseToAnyPublisher() }
    /// The link the attached device runs over, for the status row.
    @Published private(set) var currentLink: LinkDeviceLink?
    /// Read from USB, not the hub, so a board the hub never attaches (on
    /// firmware older than 1.1.7) can still be seen and updated.  Over Wi-Fi,
    /// from the protocol version the hub read.
    var deviceProtocol: DeviceProtocolState { protocolSubject.value }
    /// Straight to USB: the hub never attaches a legacy board, so no router
    /// could carry it.
    func enterLegacyBootloader() -> LinkStatus { usb.enterLegacyBootloader() }
    /// Over Wi-Fi, from the attached board's own SYS.PAGE_COMMANDS: USB's
    /// answer would describe whichever board it has open.
    func implements(_ command: VendorCommand, set: Bool) -> Bool? {
        guard hub.attachment?.link.isWireless == true else { return usb.implements(command, set: set) }
        return wifiCommands.get(generation: generation)?.implements(command, set: set)
    }

    /// Reads SYS.PAGE_COMMANDS through the hub once per Wi-Fi attachment; USB
    /// reads its own when it opens the board.
    func prepareCapabilities() {
        guard hub.attachment?.link.isWireless == true else { return }
        let gen = generation
        guard wifiCommands.get(generation: gen) == nil else { return }
        let set = DeviceCommandSet.read { page in
            self.getControlResult(request: VC.SYS.PAGE_COMMANDS.number, value: page,
                                  index: VC.SYS.PAGE_COMMANDS.usbIndex, length: 64)
        }
        if generation == gen { wifiCommands.set(set, generation: gen) }
    }
    private let wifiCommands = CommandSetCache()
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { protocolSubject.eraseToAnyPublisher() }

    func selectDevice(_ device: DSPiDevice) {
        let onUSB = usbDevices.contains { $0.serial == device.serial }
        if !onUSB, hub.wifiReachable.contains(where: { $0.serial == device.serial }) {
            hub.selectWiFiDevice(serial: device.serial)
            return
        }
        hub.releaseWiFi()
        usb.selectDevice(device)
    }
    /// Take Control of a device another controller holds over Wi-Fi.
    func takeWiFiControl(serial: String) { hub.takeWiFiControl(serial: serial) }

    /// Lets the composite stop the hub auto-connecting a Wi-Fi device while
    /// the view model is on a remote device a person picked.
    func setWiFiAutoConnectGate(_ allowed: @escaping () -> Bool) {
        hub.wifiAutoConnectAllowed = allowed
    }
    func reconnect() { usb.reconnect() }
    func disconnect() {
        hub.releaseWiFi()
        usb.disconnect()
    }
    func markDisconnected() {
        if hub.attachment?.link.isWireless == true { hub.wifiLinkFailed() } else { usb.markDisconnected() }
    }

    // MARK: - Merged lists

    private let devicesSubject = CurrentValueSubject<[DSPiDevice], Never>([])
    private let selectedSubject = CurrentValueSubject<DSPiDevice?, Never>(nil)
    private let errorSubject = CurrentValueSubject<String?, Never>(nil)
    private let protocolSubject = CurrentValueSubject<DeviceProtocolState, Never>(.unknown)
    private var cancellables = Set<AnyCancellable>()

    /// The sources as last emitted.  USBDevice publishes from @Published,
    /// which fires before the property is stored, so it is never read back.
    private var usbDevices: [DSPiDevice] = []
    private var usbSelected: DSPiDevice?
    /// The last board USB had selected, to tell an unplug from no USB at all.
    private var lastUSBSerial: String?
    private var usbError: String?
    private var usbProtocol: DeviceProtocolState = .unknown
    private var wifiDevices: [WiFiReachableDevice] = []
    private var wifiFocus: String?
    private var wifiError: String?
    private var attachment: HubAttachment?

    private func followSources() {
        usb.availableDevicesPublisher
            .sink { [weak self] in self?.usbDevices = $0; self?.publishAll(forceDevices: true) }
            .store(in: &cancellables)
        usb.selectedDevicePublisher
            .sink { [weak self] device in
                guard let self else { return }
                self.usbSelected = device
                if let device { self.lastUSBSerial = device.serial }
                self.publishAll(forceSelection: true)
            }
            .store(in: &cancellables)
        usb.errorMessagePublisher
            .sink { [weak self] in self?.usbError = $0; self?.publishError() }
            .store(in: &cancellables)
        usb.deviceProtocolPublisher
            .sink { [weak self] in self?.usbProtocol = $0; self?.publishProtocol() }
            .store(in: &cancellables)
        hub.wifiReachablePublisher
            .sink { [weak self] in self?.wifiDevices = $0; self?.publishAll() }
            .store(in: &cancellables)
        hub.wifiFocusPublisher
            .sink { [weak self] in self?.wifiFocus = $0; self?.publishAll() }
            .store(in: &cancellables)
        hub.wifiErrorPublisher
            .sink { [weak self] in self?.wifiError = $0; self?.publishError() }
            .store(in: &cancellables)
        hub.attachmentPublisher
            .sink { [weak self] in
                guard let self else { return }
                if self.attachment != $0 {
                    self.epochLock.lock(); self.attachmentEpoch &+= 1; self.epochLock.unlock()
                }
                self.attachment = $0
                if self.currentLink != $0?.link { self.currentLink = $0?.link }
                self.publishAll()
            }
            .store(in: &cancellables)
    }

    private func publishAll(forceDevices: Bool = false, forceSelection: Bool = false) {
        publishDevices(force: forceDevices)
        publishSelection(force: forceSelection)
        publishError()
        publishProtocol()
    }

    /// The serial the hub holds over Wi-Fi, attached or on its way.
    private var heldOverWiFi: String? {
        if let a = attachment, a.link.isWireless { return a.serial }
        return wifiFocus
    }

    /// The device the selection follows when it is not USB's own.  USB drops
    /// an unplugged board before the hub hears of it, so the attached device
    /// holds the selection until the hub has failed over or let go.
    private var heldSerial: String? {
        if let held = heldOverWiFi { return held }
        guard let a = attachment, a.serial == lastUSBSerial,
              !usbDevices.contains(where: { $0.serial == a.serial }) else { return nil }
        return a.serial
    }

    private func wifiEntry(_ serial: String) -> DSPiDevice {
        let reachable = wifiDevices.first { $0.serial == serial }
        return DSPiDevice(serial: serial, locationID: 0, remoteName: reachable?.name, link: reachable?.link ?? .wifi,
                          inUseBy: heldOverWiFi == serial ? nil : reachable?.heldBy)
    }

    /// A held device keeps USB as its link until the hub has failed it over.
    private func heldEntry(_ serial: String) -> DSPiDevice {
        var entry = wifiEntry(serial)
        if let a = attachment, a.serial == serial { entry.link = a.link }
        return entry
    }

    /// A USB-listed board carries the link the hub has it on, which is
    /// Wi-Fi only while USB re-enumerates under a device held there.
    private func usbEntry(_ d: DSPiDevice) -> DSPiDevice {
        var entry = d
        entry.link = attachment?.serial == d.serial ? attachment?.link : .usb
        return entry
    }

    /// A USB emission always passes through, as it did before Wi-Fi, since
    /// the composite reacts to every one; a hub change only when it changes.
    private func publishDevices(force: Bool) {
        var list = usbDevices.map(usbEntry)
        var seen = Set(list.map { $0.serial })
        for d in wifiDevices where seen.insert(d.serial).inserted { list.append(wifiEntry(d.serial)) }
        if let held = heldSerial, seen.insert(held).inserted { list.append(heldEntry(held)) }
        let old = devicesSubject.value
        if force || old.map({ $0.serial }) != list.map({ $0.serial })
            || old.map({ $0.remoteName }) != list.map({ $0.remoteName })
            || old.map({ $0.link }) != list.map({ $0.link })
            || old.map({ $0.inUseBy }) != list.map({ $0.inUseBy }) {
            devicesSubject.send(list)
        }
    }

    private func publishSelection(force: Bool) {
        let selected: DSPiDevice? = heldSerial.map { held in
            usbDevices.first { $0.serial == held }.map(usbEntry) ?? heldEntry(held)
        } ?? usbSelected.map(usbEntry)
        if force || selectedSubject.value?.serial != selected?.serial
            || selectedSubject.value?.link != selected?.link { selectedSubject.send(selected) }
    }

    /// USB's "Device Removed" is stale while the hub still holds the device.
    private func publishError() {
        let message = wifiError ?? (heldSerial == nil ? usbError : nil)
        if errorSubject.value != message { errorSubject.send(message) }
    }

    private func publishProtocol() {
        var state = usbProtocol
        if let a = attachment, a.link.isWireless,
           let p = hub.registry.device(serial: a.serial)?.info.protocolVersion {
            state = .paged(major: UInt8(clamping: p.major), minor: UInt8(clamping: p.minor))
        }
        if protocolSubject.value != state { protocolSubject.send(state) }
    }

    // MARK: - Transfers, through the hub router

    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {
        let req = LinkCmdRequest(tag: 0, handle: hub.currentHandle, direction: .set,
                                 bRequest: request, wValue: value, wIndex: index, payload: data)
        hub.submit(req, from: localSession.id) { response in
            if response.status == .locked { DeviceLock.notice.post() }
        }
    }

    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        let req = LinkCmdRequest(tag: 0, handle: hub.currentHandle, direction: .set,
                                 bRequest: request, wValue: value, wIndex: index, payload: data)
        hub.submit(req, from: localSession.id) { response in
            if response.status == .locked { DeviceLock.notice.post() }
            completion(response.status)
        }
    }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16)
        -> Result<Data, LinkStatus> {
        get(request: request, value: value, index: index, length: length, disposable: false)
    }

    func pollControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16)
        -> Result<Data, LinkStatus> {
        get(request: request, value: value, index: index, length: length, disposable: true)
    }

    private func get(request: UInt8, value: UInt16, index: UInt16, length: UInt16,
                     disposable: Bool) -> Result<Data, LinkStatus> {
        var req = LinkCmdRequest(tag: 0, handle: hub.currentHandle, direction: .get,
                                 bRequest: request, wValue: value, wIndex: index, wLength: length)
        req.disposable = disposable
        // The command layer calls this synchronously off the main thread and
        // expects the bytes back, so block on the hub's completion.  The router
        // always completes exactly once, and runs the device call on its own
        // queues, so this cannot deadlock against itself.  The wait is bounded
        // all the same: a completion that never came would otherwise freeze
        // the caller's thread for good.
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox()
        hub.submit(req, from: localSession.id) { response in
            box.set(response.status == .ok ? .success(response.payload) : .failure(response.status))
            sem.signal()
        }
        guard sem.wait(timeout: .now() + syncWaitTimeout) == .success else { return .failure(.timeout) }
        let result = box.get() ?? .failure(.timeout)
        if case .failure(.locked) = result { DeviceLock.notice.post() }
        return result
    }

    // MARK: - Lock

    /// With no device attached there is no router to lock; the flow then
    /// fails on its own commands as NO_DEVICE, which is the truer message.
    func acquireDeviceLock(reason: String, timeout: TimeInterval) -> Bool {
        guard hub.isDeviceAttached else { return true }
        DeviceLock.notice.note(DeviceLock.lockedMessage)
        let granted = hub.acquireLock(session: localSession.id, timeout: min(timeout, DeviceLock.maxTimeout))
        if !granted { DeviceLock.notice.post() }
        return granted
    }

    func releaseDeviceLock() {
        hub.releaseLock(session: localSession.id)
    }

    /// The completion may land after a timed-out wait has returned; the box
    /// keeps that late write off the caller's stack.
    private final class ResultBox {
        private var value: Result<Data, LinkStatus>?
        private let lock = NSLock()
        func set(_ v: Result<Data, LinkStatus>) { lock.lock(); value = v; lock.unlock() }
        func get() -> Result<Data, LinkStatus>? { lock.lock(); defer { lock.unlock() }; return value }
    }

    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
        notifyFanout.add(handler)
    }
}
