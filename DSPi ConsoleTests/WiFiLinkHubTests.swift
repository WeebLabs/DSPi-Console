//
//  WiFiLinkHubTests.swift
//  DSPi ConsoleTests
//
//  The hub and one board's links: a lost USB is a detach, the board returns
//  through auto-connect, a board on Wi-Fi moves to USB in place when it is
//  plugged in, and a dead Wi-Fi path drops it.  No network: the path is a fake.
//

import XCTest
import Combine
@testable import DSPi_Console

/// A WiFiDevicePath under the test's control.  It answers every command OK.
final class FakeWiFiPath: WiFiDevicePath {
    let serial: String
    let linkKind: LinkDeviceLink
    private let lock = NSLock()
    private var _info: HubDeviceInfo
    private var _answers = true
    private var _wants = false
    private var _handler: ((LinkNotification) -> Void)?
    private var _accessProblem: WiFiAccessProblem?
    private var _starts = 0, _stops = 0, _probes = 0
    private var _log: [LinkCmdRequest] = []
    let livenessSubject = CurrentValueSubject<WiFiLiveness, Never>(.idle)

    init(serial: String, link: LinkDeviceLink = .wifi) {
        self.serial = serial
        self.linkKind = link
        _info = HubDeviceInfo(serial: serial, platform: 1, firmware: "1.1.7", outputs: 9,
                              inputs: 8, wireVersion: 30, link: link)
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// False: the device does not answer, so a probe never completes.
    var answers: Bool { get { locked { _answers } } set { locked { _answers = newValue } } }
    var starts: Int { locked { _starts } }
    var stops: Int { locked { _stops } }
    var probes: Int { locked { _probes } }
    var executed: [LinkCmdRequest] { locked { _log } }
    /// Anything at all sent towards the device.
    var contacted: Bool { starts > 0 || probes > 0 || !executed.isEmpty || wantsNotifications }

    var info: HubDeviceInfo { locked { _info } }
    var generation: UInt64 { 1 }
    var isConnected: Bool { locked { _answers && _accessProblem == nil } }
    var liveness: WiFiLiveness { livenessSubject.value }
    var livenessPublisher: AnyPublisher<WiFiLiveness, Never> { livenessSubject.eraseToAnyPublisher() }
    var accessProblem: WiFiAccessProblem? { locked { _accessProblem } }
    var onNotification: ((LinkNotification) -> Void)? {
        get { locked { _handler } }
        set { locked { _handler = newValue } }
    }
    var wantsNotifications: Bool {
        get { locked { _wants } }
        set { locked { _wants = newValue } }
    }

    func start() { locked { _starts += 1 } }
    func stop() { locked { _stops += 1 } }

    // One network controller, as the engine plays it against the firmware.
    private var _holder: String??
    private var _takeArmed = false
    private var _takes = 0, _prepares = 0, _releases = 0
    /// Another controller holds the device: `.some(name)`, "" anonymous; nil free.
    var holder: String?? { get { locked { _holder } } set { locked { _holder = newValue } } }
    var takes: Int { locked { _takes } }
    var prepares: Int { locked { _prepares } }
    var releases: Int { locked { _releases } }
    func takeControl() {
        locked {
            _takes += 1
            _takeArmed = true
            if _accessProblem?.isHeldElsewhere == true { _accessProblem = nil }
        }
    }
    func prepareToConnect() {
        locked {
            _prepares += 1
            if _accessProblem?.isHeldElsewhere == true { _accessProblem = nil }
        }
    }
    func release(wait: TimeInterval) { locked { _releases += 1; _stops += 1 } }

    func probe(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        let answer: Bool = locked {
            _probes += 1
            guard _accessProblem?.isTerminal != true else { return false }
            if let h = _holder, !_takeArmed {
                _accessProblem = .inUse(holder: h)
                return false
            }
            _takeArmed = false
            _holder = nil
            return _answers
        }
        guard answer else {
            if accessProblem != nil { livenessSubject.send(.offline); DispatchQueue.global().async { completion(false) } }
            return
        }
        livenessSubject.send(.online)
        DispatchQueue.global().async { completion(true) }
    }

    private var _responder: ((LinkCmdRequest) -> LinkCmdResponse?)?
    /// Per-request answer; nil falls through to OK with zeros.
    var responder: ((LinkCmdRequest) -> LinkCmdResponse?)? {
        get { locked { _responder } } set { locked { _responder = newValue } }
    }

    func execute(_ request: LinkCmdRequest) -> LinkCmdResponse {
        locked { _log.append(request) }
        if let r = responder?(request) { return r }
        return LinkCmdResponse(tag: request.tag, status: .ok,
                               payload: request.direction == .get ? Data(count: Int(request.wLength)) : Data())
    }

    /// The device refused this Mac: the link reads offline, as the engine's does.
    func refuse(_ problem: WiFiAccessProblem) {
        locked { _accessProblem = problem }
        livenessSubject.send(.offline)
    }

    /// A notification datagram, delivered as the real link does: only while wanted.
    func deliver(_ packet: Data) {
        let handler: ((LinkNotification) -> Void)? = locked { _wants ? _handler : nil }
        handler?(LinkNotification(packet: packet, origin: 0, receivedAt: Date()))
    }
}

final class WiFiLinkHubTests: XCTestCase {
    private static let serial = "0123456789ABCDEF"
    private static let otherSerial = "FEDCBA9876543210"
    private static let token = Data(repeating: 0x5A, count: 8)

    private var suites: [String] = []

    override func tearDown() {
        for s in suites { UserDefaults().removePersistentDomain(forName: s) }
        suites = []
        super.tearDown()
    }

    /// Everything one test needs: a hub on an inert USBDevice, its local
    /// transport, a USB board, and a coordinator with one adopted device.
    private struct Rig {
        let hub: LinkHub
        let usb: USBDevice
        let transport: HubTransport
        let board: LinkFakeDevice
        let links: WiFiLinkCoordinator
        let records: WiFiDeviceRecords
        let made: LinkLockedBox<String>
        var path: FakeWiFiPath? { links.path(forSerial: WiFiLinkHubTests.serial) as? FakeWiFiPath }
    }

    private func makeRig(tokens: [String: Data] = [WiFiLinkHubTests.serial: WiFiLinkHubTests.token],
                         adopt: [String] = [WiFiLinkHubTests.serial],
                         attachUSB: Bool = true) -> Rig {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("wifi-link-hub-\(UUID().uuidString).json"))
        let hub = LinkHub(usb: usb, policy: LinkPolicy.bundled ?? .empty, auth: auth)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))   // the inert USBDevice's initial false
        hub.wifiConnectWindow = 0.5

        let suite = "wifi-link-hub-\(UUID().uuidString)"
        suites.append(suite)
        let records = WiFiDeviceRecords(defaults: UserDefaults(suiteName: suite)!)
        for (i, serial) in adopt.enumerated() {
            records.save(WiFiDeviceRecord(serial: serial, mac: "02:00:00:00:00:0\(i + 1)", port: WiFiTuning.defaultPort,
                                          lastHost: "127.0.0.1", adoptedAt: Date()))
        }
        let made = LinkLockedBox<String>()
        let links = WiFiLinkCoordinator(records: records,
                                        hasToken: { tokens[$0] != nil },
                                        token: { tokens[$0] },
                                        makePath: { serial, _, _, _ in made.add(serial); return FakeWiFiPath(serial: serial) })
        links.recordsChanged()
        hub.wifiLinks = links

        let transport = HubTransport(hub: hub, usb: usb)
        let board = LinkFakeDevice(serial: Self.serial)
        if attachUSB {
            let listed = DSPiDevice(serial: Self.serial, locationID: 1)
            usb.availableDevices = [listed]
            usb.selectedDevice = listed
            hub.usbDeviceFactory = { _ in board }
            hub.usbConnectionChanged(connected: true, generation: 1)
            XCTAssertTrue(spin { hub.attachment == HubAttachment(serial: Self.serial, link: .usb) })
        }
        return Rig(hub: hub, usb: usb, transport: transport, board: board, links: links,
                   records: records, made: made)
    }

    /// USB unplugs the board as USBDevice.onTerminated does: list and
    /// selection first, then the connection flag the hub follows.
    private func unplug(_ rig: Rig) {
        rig.usb.availableDevices = []
        rig.usb.selectedDevice = nil
        rig.hub.usbConnectionChanged(connected: false, generation: 1)
    }

    private func spin(_ timeout: TimeInterval = 3, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    /// Attach the board over Wi-Fi as a person's pick.
    private func pickOverWiFi(_ rig: Rig) {
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: .wifi) })
    }

    // MARK: - USB loss

    func testUSBUnplugIsADetachEvenWithALiveWiFiPath() {
        let rig = makeRig()
        rig.links.update(discovered: [discovered(Self.serial, name: "Desk")])
        var connected: [Bool] = []
        let c = rig.transport.isConnectedPublisher.dropFirst().sink { connected.append($0) }

        unplug(rig)
        XCTAssertFalse(rig.hub.isDeviceAttached, "at once, with no Wi-Fi attempt in between")
        XCTAssertEqual(connected, [false])
        XCTAssertEqual(rig.hub.registry.device(serial: Self.serial)?.state, .offline)
        XCTAssertNil(rig.transport.selectedDevice)
        XCTAssertNil(rig.hub.wifiFocus)
        XCTAssertNil(rig.hub.wifiRetrySerial)
        _ = spin(0.3) { false }
        XCTAssertFalse(rig.path?.contacted ?? true, "nothing is sent over Wi-Fi")
        withExtendedLifetime(c) {}
    }

    /// The board, still powered, answers on Wi-Fi: it returns as an arrival
    /// under its old handle, and a hub client sees it leave and come back.
    func testTheBoardAnsweringOnWiFiAfterAnUnplugReturnsThroughAutoConnect() throws {
        let rig = makeRig()
        let handle = rig.hub.currentHandle
        let remote = rig.hub.openSession(role: .control)
        let events = LinkLockedBox<DeviceRegistryEvent>()
        remote.onDeviceEvent = { events.add($0) }
        let resyncs = LinkLockedBox<LinkResyncFrame>()
        remote.onResync = { resyncs.add($0) }
        var connected: [Bool] = []
        let c = rig.transport.isConnectedPublisher.dropFirst().sink { connected.append($0) }

        unplug(rig)
        rig.links.update(discovered: [discovered(Self.serial, name: "Desk")])
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: .wifi) })
        XCTAssertEqual(connected, [false, true])
        XCTAssertNil(rig.hub.wifiFocus, "automatic, so USB still wins")
        XCTAssertEqual(rig.hub.currentHandle, handle, "back inside the grace")
        XCTAssertEqual(rig.transport.selectedDevice?.serial, Self.serial)
        XCTAssertEqual(rig.transport.currentLink, .wifi)
        let states: [LinkDeviceState] = events.all.compactMap {
            if case .changed(let d) = $0, d.info.serial == Self.serial { return d.state }
            return nil
        }
        XCTAssertEqual(states.first, .offline)
        XCTAssertEqual(states.last, .online)
        XCTAssertTrue(linkWaitUntil(2) { resyncs.all.count == 1 })
        XCTAssertEqual(resyncs.all.first, LinkResyncFrame(handle: handle, reason: 1))
        withExtendedLifetime(c) {}
    }

    func testUSBReturnMovesAnAutoConnectedBoardBackInPlace() {
        let rig = makeRig()
        let handle = rig.hub.currentHandle
        unplug(rig)
        rig.links.update(discovered: [discovered(Self.serial, name: "Desk")])
        XCTAssertTrue(spin { rig.hub.attachment?.link == .wifi })
        let path = rig.path!
        let stopsBefore = path.stops
        var connected: [Bool] = []
        let c = rig.transport.isConnectedPublisher.dropFirst().sink { connected.append($0) }
        let remote = rig.hub.openSession(role: .control)
        let resyncs = LinkLockedBox<LinkResyncFrame>()
        remote.onResync = { resyncs.add($0) }

        let listed = DSPiDevice(serial: Self.serial, locationID: 1)
        rig.usb.availableDevices = [listed]
        rig.usb.selectedDevice = listed
        rig.hub.usbConnectionChanged(connected: true, generation: 2)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .usb })

        XCTAssertFalse(connected.contains(false), "make before break")
        XCTAssertEqual(rig.hub.currentHandle, handle)
        XCTAssertEqual(rig.hub.registry.device(serial: Self.serial)?.info.link, .usb)
        XCTAssertFalse(path.wantsNotifications, "the Wi-Fi keepalive stops")
        XCTAssertGreaterThan(path.stops, stopsBefore)
        XCTAssertTrue(linkWaitUntil(2) { resyncs.all.count == 1 })
        XCTAssertEqual(rig.transport.currentLink, .usb)
        XCTAssertEqual(rig.transport.selectedDevice?.serial, Self.serial)

        _ = rig.transport.getControlResult(request: VC.MEAS.LEVELS.number, value: 0,
                                           index: VC.MEAS.LEVELS.usbIndex, length: 4)
        XCTAssertTrue(rig.board.executedCodes.contains(VC.MEAS.LEVELS.id), "commands run over USB again")
        withExtendedLifetime(c) {}
    }

    /// No person picked the Wi-Fi board, so a different board plugged in on USB takes over.
    func testAnotherUSBBoardReplacesAnAutoConnectedOne() {
        let rig = makeRig(attachUSB: false)
        rig.links.update(discovered: [discovered(Self.serial, name: "Desk")])
        XCTAssertTrue(spin { rig.hub.attachment?.link == .wifi })
        let other = LinkFakeDevice(serial: Self.otherSerial)
        let listed = DSPiDevice(serial: Self.otherSerial, locationID: 2)
        rig.usb.availableDevices = [listed]
        rig.usb.selectedDevice = listed
        rig.hub.usbDeviceFactory = { _ in other }
        rig.hub.usbConnectionChanged(connected: true, generation: 1)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.otherSerial, link: .usb) })
        XCTAssertGreaterThan(rig.path?.releases ?? 0, 0, "the Wi-Fi board is let go with BYE")
    }

    func testAccessProblemWhileAttachedTakesTheDeviceOfflineWithItsMessage() {
        let rig = makeRig(attachUSB: false)
        pickOverWiFi(rig)

        rig.path?.refuse(.tokenRejected)
        XCTAssertTrue(spin { !rig.hub.isDeviceAttached })
        XCTAssertEqual(rig.hub.registry.device(serial: Self.serial)?.state, .offline)
        XCTAssertTrue(spin { rig.transport.errorMessage == WiFiAccessProblem.tokenRejected.userMessage })
        XCTAssertEqual(rig.path?.wantsNotifications, false)
        XCTAssertNil(rig.transport.currentLink)
    }

    func testOfflineLivenessWhileAttachedIsANormalDrop() {
        let rig = makeRig(attachUSB: false)
        pickOverWiFi(rig)

        rig.path?.livenessSubject.send(.offline)
        XCTAssertTrue(spin { !rig.hub.isDeviceAttached })
        XCTAssertEqual(rig.hub.registry.device(serial: Self.serial)?.state, .offline)
        XCTAssertTrue(spin { rig.transport.errorMessage == LinkHub.wifiLostMessage })
    }

    // MARK: - Notifications

    func testWiFiNotificationsReachSessionsOnlyWhileAttachedAndSourceTenIsOurs() {
        let rig = makeRig()
        let remote = rig.hub.openSession(role: .control)
        let frames = LinkLockedBox<LinkNotifyFrame>()
        remote.onNotify = { frames.add($0) }
        let path = rig.path!

        path.wantsNotifications = true   // as if left wanting: not attached, so ignored
        path.onNotification = { rig.hub.ingest($0, via: .wifi) }
        path.deliver(makeParamChangedPacket(source: PARAM_SRC_UDP))
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertTrue(frames.all.isEmpty, "nothing from Wi-Fi while USB is attached")
        path.wantsNotifications = false

        unplug(rig)
        pickOverWiFi(rig)

        // A USB-origin packet arriving late is not this link's.
        rig.hub.ingest(LinkNotification(packet: makeParamChangedPacket(source: 1), origin: 0,
                                        receivedAt: Date()), via: .usb)

        rig.transport.sendControlRequest(request: VC.ROUTE.MASTER_VOLUME.number, value: 0,
                                         index: VC.ROUTE.MASTER_VOLUME.usbIndex, data: Data(count: 4))
        XCTAssertTrue(linkWaitUntil(2) { path.executed.contains { $0.commandID == VC.ROUTE.MASTER_VOLUME.id } })
        path.deliver(makeParamChangedPacket(source: PARAM_SRC_UDP, seq: 2))
        XCTAssertTrue(linkWaitUntil(2) { frames.all.count == 1 })
        XCTAssertEqual(frames.all.first?.origin, LinkHub.localSessionID, "source 10 is attributed to the writer")

        path.deliver(makeParamChangedPacket(source: 1, seq: 3))
        XCTAssertTrue(linkWaitUntil(2) { frames.all.count == 2 })
        XCTAssertEqual(frames.all.last?.origin, 0, "HOST_SET over Wi-Fi is some USB host, not us")

        // Back on USB, the path's notifications stop reaching sessions.
        let listed = DSPiDevice(serial: Self.serial, locationID: 1)
        rig.usb.availableDevices = [listed]
        rig.usb.selectedDevice = listed
        rig.hub.usbConnectionChanged(connected: true, generation: 2)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .usb })
        path.wantsNotifications = true
        path.deliver(makeParamChangedPacket(source: PARAM_SRC_UDP, seq: 4))
        rig.hub.ingest(LinkNotification(packet: makeParamChangedPacket(source: PARAM_SRC_UDP, seq: 5),
                                        origin: 0, receivedAt: Date()), via: .wifi)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(frames.all.count, 2)
    }

    func testUDPSourceIsHostSourcedOnlyOverWiFi() {
        let udp = LinkNotification(packet: makeParamChangedPacket(source: PARAM_SRC_UDP), origin: 0, receivedAt: Date())
        let host = LinkNotification(packet: makeParamChangedPacket(source: 1), origin: 0, receivedAt: Date())
        XCTAssertFalse(udp.isHostSourced, "USB attribution is unchanged")
        XCTAssertTrue(host.isHostSourced)
        XCTAssertTrue(udp.isUDPSourced)
        XCTAssertFalse(host.isUDPSourced)
    }

    // MARK: - Selection

    func testAvailableDevicesMergeUSBAndWiFiBySerial() {
        let rig = makeRig(tokens: [Self.serial: Self.token, Self.otherSerial: Self.token],
                          adopt: [Self.serial, Self.otherSerial])
        rig.links.update(discovered: [discovered(Self.serial, name: "Desk"),
                                      discovered(Self.otherSerial, name: "Rack")])
        XCTAssertTrue(spin { rig.transport.availableDevices.count == 2 })
        let serials = rig.transport.availableDevices.map { $0.serial }
        XCTAssertEqual(serials, [Self.serial, Self.otherSerial], "USB first, one entry per serial")
        XCTAssertEqual(rig.transport.availableDevices.last?.remoteName, "Rack")
        XCTAssertEqual(rig.transport.selectedDevice?.serial, Self.serial)
        XCTAssertEqual(rig.transport.currentLink, .usb)
    }

    func testSelectingAWiFiOnlyDeviceAttachesItsPath() throws {
        let rig = makeRig(tokens: [Self.serial: Self.token, Self.otherSerial: Self.token],
                          adopt: [Self.serial, Self.otherSerial])
        rig.links.update(discovered: [discovered(Self.otherSerial, name: "Rack")])
        XCTAssertTrue(spin { rig.transport.availableDevices.count == 2 })
        let other = try XCTUnwrap(rig.transport.availableDevices.first { $0.serial == Self.otherSerial })

        rig.transport.selectDevice(other)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.otherSerial, link: .wifi) })
        XCTAssertEqual(rig.transport.selectedDevice?.serial, Self.otherSerial)
        XCTAssertEqual(rig.hub.registry.device(serial: Self.otherSerial)?.info.link, .wifi)
        XCTAssertEqual(rig.hub.registry.device(serial: Self.serial)?.state, .offline,
                       "the USB board is no longer attached")
        XCTAssertEqual(rig.transport.implements(VC.RADIO.STATUS, set: false), nil)
        XCTAssertEqual(rig.transport.deviceProtocol, .unknown, "the fake reports no protocol version")

        // The USB board re-enumerating does not take the Wi-Fi device away.
        rig.hub.usbConnectionChanged(connected: true, generation: 2)
        _ = spin(0.3) { false }
        XCTAssertEqual(rig.hub.attachment, HubAttachment(serial: Self.otherSerial, link: .wifi))

        // Picking the USB board again lets it attach.  (The transport's own
        // selectDevice would also reopen it through IOKit.)
        rig.hub.releaseWiFi()
        XCTAssertNil(rig.hub.wifiFocus)
        XCTAssertFalse(rig.hub.isDeviceAttached)
        rig.hub.usbConnectionChanged(connected: true, generation: 3)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: .usb) })
    }

    // MARK: - Coordinator

    func testADeviceWithNoStoredTokenIsNeverContacted() {
        let rig = makeRig(tokens: [:], attachUSB: false)
        rig.links.update(discovered: [discovered(Self.serial, name: "Desk")])
        XCTAssertNil(rig.links.path(forSerial: Self.serial))
        XCTAssertTrue(rig.made.all.isEmpty, "no path is ever built")
        XCTAssertTrue(rig.links.reachable.isEmpty)
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertFalse(rig.hub.isDeviceAttached)
        XCTAssertTrue(rig.made.all.isEmpty)
    }

    func testAnAdoptedDeviceIsNotContactedUntilTheHubNeedsIt() {
        let rig = makeRig()
        rig.links.update(discovered: [discovered(Self.serial, name: "Desk")])
        XCTAssertEqual(rig.made.all, [Self.serial])
        XCTAssertFalse(rig.path?.contacted ?? true, "USB is attached, so nothing goes over Wi-Fi")
    }

    func testAReplyWithoutASerialIsMatchedByTheRecordedMAC() {
        let rig = makeRig(attachUSB: false)
        var d = discovered(nil, name: "Desk")
        d.mac = "02:00:00:00:00:01"
        rig.links.update(discovered: [d])
        XCTAssertEqual(rig.links.reachable.map { $0.serial }, [Self.serial])
    }

    func testAnUnadoptedSerialIsIgnored() {
        let rig = makeRig(attachUSB: false)
        rig.links.update(discovered: [discovered(Self.otherSerial, name: "Stranger")])
        XCTAssertNil(rig.links.path(forSerial: Self.otherSerial))
        XCTAssertFalse(rig.links.reachable.contains { $0.serial == Self.otherSerial })
    }

    func testANewTokenReplacesThePathEvenWhileItIsLive() {
        var stored = [Self.serial: Self.token, Self.otherSerial: Self.token]
        let suite = "wifi-link-hub-\(UUID().uuidString)"
        suites.append(suite)
        let records = WiFiDeviceRecords(defaults: UserDefaults(suiteName: suite)!)
        for serial in [Self.serial, Self.otherSerial] {
            records.save(WiFiDeviceRecord(serial: serial, mac: "02:00:00:00:00:01", port: WiFiTuning.defaultPort,
                                          lastHost: "127.0.0.1", adoptedAt: Date()))
        }
        var used: [String: Data] = [:]
        let links = WiFiLinkCoordinator(records: records, hasToken: { stored[$0] != nil }, token: { stored[$0] },
                                        makePath: { serial, _, _, token in
                                            used[serial] = token
                                            return FakeWiFiPath(serial: serial)
                                        })
        links.recordsChanged()
        let old = links.path(forSerial: Self.serial) as? FakeWiFiPath
        let other = links.path(forSerial: Self.otherSerial)
        old?.livenessSubject.send(.online)

        let fresh = Data(repeating: 0x5A, count: WiFiWire.tokenLength)
        stored[Self.serial] = fresh
        NotificationCenter.default.post(name: .wifiTokenChanged, object: Self.serial)
        XCTAssertEqual(used[Self.serial], fresh)
        XCTAssertFalse(links.path(forSerial: Self.serial) === old)
        XCTAssertEqual(old?.stops, 1)
        XCTAssertTrue(links.path(forSerial: Self.otherSerial) === other, "another device's path is left alone")
    }

    func testForgettingAnAttachedDeviceDropsIt() {
        let rig = makeRig(attachUSB: false)
        pickOverWiFi(rig)
        rig.records.remove(serial: Self.serial)
        rig.links.recordsChanged()
        XCTAssertTrue(spin { !rig.hub.isDeviceAttached })
    }

    private func discovered(_ serial: String?, name: String?) -> WiFiDiscoveredDevice {
        WiFiDiscoveredDevice(id: serial.map { "sn:\($0)" } ?? "host:127.0.0.1", serial: serial, mac: nil,
                             host: "127.0.0.1", port: WiFiTuning.defaultPort, name: name, platform: 1,
                             firmware: nil, vendorMajor: 1, wireVersion: 1, tokenProvisioned: true,
                             bonjourInstance: nil, sources: [.discover], lastSeen: Date())
    }
}

// MARK: - Link session

final class WiFiLinkSessionTests: XCTestCase {
    private func makeStack() -> (LinkHub, LinkAuthStore, LinkPolicy) {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("wifi-lsh-\(UUID().uuidString).json"))
        auth.authMode = LinkAuthMode.none   // every session is admin
        let policy = LinkPolicy.bundled ?? LinkPolicy.empty
        return (LinkHub(usb: usb, policy: policy, auth: auth), auth, policy)
    }

    private final class Sink {
        private let lock = NSLock()
        private var _messages: [LinkMessage] = []
        var messages: [LinkMessage] { lock.lock(); defer { lock.unlock() }; return _messages }
        func receive(_ o: LinkOutbound) {
            if case .text(let d) = o, let m = try? LinkMessage.decode(d) {
                lock.lock(); _messages.append(m); lock.unlock()
            }
        }
        func lastOk() -> LinkOk? {
            for m in messages.reversed() { if case .ok(let ok) = m { return ok } }
            return nil
        }
        func lastErr() -> LinkErr? {
            for m in messages.reversed() { if case .err(let e) = m { return e } }
            return nil
        }
    }

    private func admin(_ hub: LinkHub, _ auth: LinkAuthStore, _ policy: LinkPolicy, _ sink: Sink) -> LinkSessionHandler {
        let h = LinkSessionHandler(hub: hub, auth: auth, policy: policy, peer: "127.0.0.1") { sink.receive($0) }
        h.receiveText(try! LinkMessage.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Admin"))).encoded())
        return h
    }

    private func wifiDevice() -> LinkFakeDevice {
        let d = LinkFakeDevice(serial: "0123456789ABCDEF")
        d.info.link = .wifi
        return d
    }

    func testDeviceListEncodesWiFi() throws {
        let (hub, auth, policy) = makeStack()
        hub.attachDevice(wifiDevice())
        let sink = Sink()
        let h = admin(hub, auth, policy, sink)
        h.receiveText(try LinkMessage.deviceList(LinkDeviceListRequest(id: 2)).encoded())
        let body = try XCTUnwrap(sink.lastOk()?.decodeBody(LinkDeviceListBody.self))
        XCTAssertEqual(body.devices.first?.link, .wifi)
        let raw = String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
        XCTAssertTrue(raw.contains("\"wifi\""))
        hub.detachDevice()
    }

    func testFwInstallOnAWiFiDeviceIsUnsupported() throws {
        let (hub, auth, policy) = makeStack()
        hub.attachDevice(wifiDevice())
        let sink = Sink()
        let h = admin(hub, auth, policy, sink)
        h.receiveText(try LinkMessage.fwInstall(LinkFwInstall(id: 7, handle: Int(hub.currentHandle), size: 1,
                                                              sha256: "ab")).encoded())
        XCTAssertEqual(sink.lastErr()?.code, LinkErrorCode.unsupported)
        XCTAssertEqual(sink.lastErr()?.id, 7)
        hub.detachDevice()
    }

    func testRemoteControlTokenSetIsDeniedEvenForAdmin() {
        let (hub, _, _) = makeStack()
        let device = LinkFakeDevice()
        hub.attachDevice(device)
        let remote = hub.openSession(role: .admin)
        let cmd = VC.RADIO.CTRL_TOKEN
        let req = LinkCmdRequest(tag: 3, handle: hub.currentHandle, direction: .set, bRequest: cmd.number,
                                 wValue: 0, wIndex: cmd.usbIndex, wLength: 8, payload: Data(count: 8))
        let e = expectation(description: "denied")
        hub.submit(req, from: remote.id) { r in
            XCTAssertEqual(r.status, .denied)
            e.fulfill()
        }
        wait(for: [e], timeout: 2)
        XCTAssertFalse(device.executedCodes.contains(cmd.id), "never reaches the device")

        // The local UI provisions the token itself.
        let local = hub.openSession(role: .admin, id: LinkHub.localSessionID)
        let ok = expectation(description: "local ok")
        hub.submit(req, from: local.id) { r in
            XCTAssertEqual(r.status, .ok)
            ok.fulfill()
        }
        wait(for: [ok], timeout: 2)
        hub.detachDevice()
    }
}
