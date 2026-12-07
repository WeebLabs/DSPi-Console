//
//  WiFiDeviceTransport.swift
//  DSPi Console
//
//  A DeviceTransport over one WiFiDeviceLink, for driving a Wi-Fi device
//  directly rather than through the hub.  Firmware install stays USB only.
//

import Foundation
import Combine

final class WiFiDeviceTransport: DeviceTransport {
    let link: WiFiDeviceLink
    /// The only host on this link that the firmware tags as UDP, as USB is for HOST_SET.
    let session: LinkSessionID = 1

    private let connectedSubject = CurrentValueSubject<Bool, Never>(false)
    private let devicesSubject: CurrentValueSubject<[DSPiDevice], Never>
    private let selectedSubject: CurrentValueSubject<DSPiDevice?, Never>
    private let errorSubject = CurrentValueSubject<String?, Never>(nil)
    private let protocolSubject = CurrentValueSubject<DeviceProtocolState, Never>(.unknown)
    private let fanout = NotificationFanout()
    /// Serial, so fire-and-forget writes reach the device in call order.
    private let work = DispatchQueue(label: "dspi.wifi.transport", qos: .userInitiated)
    private var cancellables = Set<AnyCancellable>()

    /// The firmware's PARAM_SRC_UDP: a write that arrived over this transport.
    static let paramSourceUDP: UInt8 = 10
    static let paramSourceBulkSet: UInt8 = 2

    init(link: WiFiDeviceLink) {
        self.link = link
        let device = DSPiDevice(serial: link.serial, locationID: 0)
        devicesSubject = CurrentValueSubject([device])
        selectedSubject = CurrentValueSubject(device)
        link.onNotification = { [weak self] n in
            guard let self else { return }
            self.fanout.publish(LinkNotification(packet: n.packet,
                                                 origin: Self.attributedOrigin(n.packet, session: self.session),
                                                 receivedAt: n.receivedAt))
        }
        link.livenessPublisher
            .sink { [weak self] _ in self?.refreshConnected() }
            .store(in: &cancellables)
        link.accessProblemPublisher
            .sink { [weak self] problem in self?.onMain { self?.errorSubject.send(problem?.userMessage) } }
            .store(in: &cancellables)
    }

    /// Start the link, read the identity, and ask for notifications.
    func connect() {
        link.start()
        link.wantsNotifications = true
        link.identify { [weak self] result in
            guard let self else { return }
            if case .success(let info) = result, let p = info.protocolVersion {
                self.onMain { self.protocolSubject.send(.paged(major: UInt8(p.major), minor: UInt8(p.minor))) }
            }
            self.refreshConnected()
        }
    }

    private func refreshConnected() {
        onMain {
            let c = self.link.isConnected
            if self.connectedSubject.value != c { self.connectedSubject.send(c) }
        }
    }

    private func onMain(_ body: @escaping () -> Void) {
        Thread.isMainThread ? body() : DispatchQueue.main.async(execute: body)
    }

    /// Like `USBNotificationReader.attributedOrigin`, but over Wi-Fi our own
    /// writes are tagged UDP; HOST_SET there means a USB host, not us.
    static func attributedOrigin(_ packet: Data, session: LinkSessionID) -> LinkSessionID {
        guard packet.count >= 5 else { return 0 }
        let sourceOffset: Int
        switch packet[packet.startIndex + 1] {
        case 0x02, 0x0C: sourceOffset = 8          // PARAM_CHANGED, CS_AUX
        case 0x03: sourceOffset = 4                // BULK_INVALIDATED
        case NOTIFY_EVT_RTA_CONFIG: sourceOffset = 16
        case NOTIFY_EVT_INPUT_SOURCE_NAME, NOTIFY_EVT_DEVICE_NAME: sourceOffset = 5
        default: return 0
        }
        guard packet.count > sourceOffset else { return 0 }
        let source = packet[packet.startIndex + sourceOffset]
        return (source == paramSourceUDP || source == paramSourceBulkSet) ? session : 0
    }

    // MARK: DeviceTransport

    var generation: UInt64 { link.generation }
    var isConnected: Bool { connectedSubject.value }
    var isConnectedPublisher: AnyPublisher<Bool, Never> { connectedSubject.eraseToAnyPublisher() }
    var availableDevices: [DSPiDevice] { devicesSubject.value }
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { devicesSubject.eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? { selectedSubject.value }
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { selectedSubject.eraseToAnyPublisher() }
    var errorMessage: String? { errorSubject.value }
    var errorMessagePublisher: AnyPublisher<String?, Never> { errorSubject.eraseToAnyPublisher() }
    var deviceProtocol: DeviceProtocolState { protocolSubject.value }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { protocolSubject.eraseToAnyPublisher() }

    /// From the board's own SYS.PAGE_COMMANDS, read once per connection.
    func implements(_ command: VendorCommand, set: Bool) -> Bool? {
        commandCache.get(generation: generation)?.implements(command, set: set)
    }

    func prepareCapabilities() {
        let gen = generation
        guard commandCache.get(generation: gen) == nil else { return }
        let set = DeviceCommandSet.read { page in
            self.getControlResult(request: VC.SYS.PAGE_COMMANDS.number, value: page,
                                  index: VC.SYS.PAGE_COMMANDS.usbIndex, length: 64)
        }
        if generation == gen { commandCache.set(set, generation: gen) }
    }
    private let commandCache = CommandSetCache()
    var retriesTimedOutReads: Bool { true }

    func selectDevice(_ device: DSPiDevice) {}

    func reconnect() {
        link.stop()
        connect()
    }

    func disconnect() {
        link.wantsNotifications = false
        link.stop()
        refreshConnected()
    }

    func markDisconnected() {
        onMain { if self.connectedSubject.value { self.connectedSubject.send(false) } }
    }

    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {
        sendControlResult(request: request, value: value, index: index, data: data) { _ in }
    }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        let r = link.execute(LinkCmdRequest(tag: 0, handle: 0, direction: .get, bRequest: request,
                                            wValue: value, wIndex: index, wLength: length))
        return r.status == .ok ? .success(r.payload) : .failure(r.status)
    }

    func pollControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        let r = link.executePoll(LinkCmdRequest(tag: 0, handle: 0, direction: .get, bRequest: request,
                                                wValue: value, wIndex: index, wLength: length))
        return r.status == .ok ? .success(r.payload) : .failure(r.status)
    }

    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        let req = LinkCmdRequest(tag: 0, handle: 0, direction: .set, bRequest: request,
                                 wValue: value, wIndex: index, payload: data)
        let link = self.link
        work.async { completion(link.execute(req).status) }
    }

    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable {
        fanout.add(handler)
    }
}
