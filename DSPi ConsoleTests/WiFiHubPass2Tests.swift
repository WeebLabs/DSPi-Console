//
//  WiFiHubPass2Tests.swift
//  DSPi ConsoleTests
//
//  Hub-side Wi-Fi rules: radio settings local only, reconnect through the
//  offline grace, one entry per device with its route, no re-sharing, the
//  Wi-Fi poll cap, the link seen by hub clients, generation on a link swap,
//  and the status feeder.  Fakes only, nothing leaves 127.0.0.1.
//

import XCTest
import Combine
@testable import DSPi_Console

private let serial = "0123456789ABCDEF"
private let otherSerial = "FEDCBA9876543210"
private let remoteSerial = "00000000REMOTE00"
private let token = Data(repeating: 0x5A, count: 8)

private func spin(_ timeout: TimeInterval = 3, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
}

/// A hub on an inert USBDevice with a coordinator over fake Wi-Fi paths.
private final class Rig {
    let usb = USBDevice(startMonitoring: false)
    let hub: LinkHub
    let transport: HubTransport
    let board = LinkFakeDevice(serial: serial)
    let links: WiFiLinkCoordinator
    let records: WiFiDeviceRecords
    private let suite = "wifi-pass2-\(UUID().uuidString)"

    init(tokens: [String: Data] = [serial: token], adopt: [String] = [serial], attachUSB: Bool = true) {
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("wifi-pass2-\(UUID().uuidString).json"))
        hub = LinkHub(usb: usb, policy: LinkPolicy.bundled ?? .empty, auth: auth)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        hub.wifiConnectWindow = 0.2
        hub.wifiRetryInterval = 0.05
        records = WiFiDeviceRecords(defaults: UserDefaults(suiteName: suite)!)
        for (i, s) in adopt.enumerated() {
            records.save(WiFiDeviceRecord(serial: s, mac: "02:00:00:00:00:0\(i + 1)", port: WiFiTuning.defaultPort,
                                          lastHost: "127.0.0.1", adoptedAt: Date()))
        }
        links = WiFiLinkCoordinator(records: records, hasToken: { tokens[$0] != nil }, token: { tokens[$0] },
                                    makePath: { s, _, _, _ in FakeWiFiPath(serial: s) })
        links.recordsChanged()
        hub.wifiLinks = links
        transport = HubTransport(hub: hub, usb: usb)
        if attachUSB { plug(generation: 1) }
    }

    deinit { UserDefaults().removePersistentDomain(forName: suite) }

    var path: FakeWiFiPath? { links.path(forSerial: serial) as? FakeWiFiPath }

    func plug(generation: UInt64) {
        let listed = DSPiDevice(serial: serial, locationID: 1)
        usb.availableDevices = [listed]
        usb.selectedDevice = listed
        hub.usbDeviceFactory = { [board] _ in board }
        hub.usbConnectionChanged(connected: true, generation: generation)
        XCTAssertTrue(spin { self.hub.attachment == HubAttachment(serial: serial, link: .usb) })
    }

    func unplug(generation: UInt64 = 1) {
        usb.availableDevices = []
        usb.selectedDevice = nil
        hub.usbConnectionChanged(connected: false, generation: generation)
    }

    /// A person picks the board over Wi-Fi.
    func pick() {
        hub.selectWiFiDevice(serial: serial)
        XCTAssertTrue(spin { self.hub.attachment == HubAttachment(serial: serial, link: .wifi) })
    }

    /// The attached Wi-Fi path goes silent and stays so.
    func dropSilently() {
        path?.answers = false
        path?.livenessSubject.send(.offline)
    }
}

private func discovered(_ s: String, name: String? = nil) -> WiFiDiscoveredDevice {
    WiFiDiscoveredDevice(id: "sn:\(s)", serial: s, mac: nil, host: "127.0.0.1", port: WiFiTuning.defaultPort,
                         name: name, platform: 1, firmware: nil, vendorMajor: 1, wireVersion: 1,
                         tokenProvisioned: true, bonjourInstance: nil, sources: [.discover], lastSeen: Date())
}

// MARK: - 1. Radio settings are local only

final class WiFiRadioPolicyTests: XCTestCase {
    private func request(_ cmd: VendorCommand, _ dir: LinkDirection, handle: UInt8) -> LinkCmdRequest {
        LinkCmdRequest(tag: 1, handle: handle, direction: dir, bRequest: cmd.number, wValue: 0,
                       wIndex: cmd.usbIndex, wLength: 8, payload: dir == .set ? Data(count: 8) : Data())
    }

    private func status(_ hub: LinkHub, _ req: LinkCmdRequest, from session: LinkSessionID) -> LinkStatus? {
        let box = LinkLockedBox<LinkStatus>()
        hub.submit(req, from: session) { box.add($0.status) }
        _ = linkWaitUntil(2) { !box.all.isEmpty }
        return box.all.first
    }

    func testRemoteAdminCannotSetAnyRadioCommandButCanRead() {
        let rig = Rig()
        let remote = rig.hub.openSession(role: .admin)
        let handle = rig.hub.currentHandle
        let sets = [VC.RADIO.CTRL_TOKEN, VC.RADIO.CTRL_CONFIG, VC.RADIO.WIFI_SSID, VC.RADIO.WIFI_PASSPHRASE,
                    VC.RADIO.WIFI_COMMIT, VC.RADIO.WIFI_FORGET, VC.RADIO.WIFI_ENABLE, VC.RADIO.BT_CONFIG,
                    VC.RADIO.AIRPLAY_CONFIG, VC.RADIO.RESTART]
        for cmd in sets {
            XCTAssertEqual(status(rig.hub, request(cmd, .set, handle: handle), from: remote.id), .denied,
                           "SET 0x\(String(cmd.id, radix: 16))")
        }
        XCTAssertFalse(rig.board.executed.contains { $0.direction == .set }, "no radio SET reached the device")

        XCTAssertEqual(status(rig.hub, request(VC.RADIO.STATUS, .get, handle: handle), from: remote.id), .ok)
        XCTAssertEqual(status(rig.hub, request(VC.RADIO.CTRL_STATUS, .get, handle: handle), from: remote.id), .ok)

        let local = rig.hub.openSession(role: .admin, id: LinkHub.localSessionID)
        XCTAssertEqual(status(rig.hub, request(VC.RADIO.CTRL_CONFIG, .set, handle: handle), from: local.id), .ok,
                       "the local UI configures the radio")
    }
}

// MARK: - 2. Reconnect through the offline grace

final class WiFiRetryTests: XCTestCase {
    func testAWiFiDropKeepsTryingAndReattachesWithTheSameHandle() {
        let rig = Rig(attachUSB: false)
        rig.pick()
        let handle = rig.hub.currentHandle
        rig.dropSilently()
        XCTAssertTrue(spin { !rig.hub.isDeviceAttached })
        XCTAssertEqual(rig.hub.wifiRetrySerial, serial)
        let probes = rig.path?.probes ?? 0
        XCTAssertTrue(spin { (rig.path?.probes ?? 0) >= probes + 2 }, "and is tried again")

        rig.path?.answers = true
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .wifi) })
        XCTAssertEqual(rig.hub.currentHandle, handle, "back inside the grace, same handle")
        XCTAssertNil(rig.hub.wifiRetrySerial)
        XCTAssertEqual(rig.transport.selectedDevice?.serial, serial)
        XCTAssertEqual(rig.path?.wantsNotifications, true)
    }

    func testADropKeepsTryingUntilTheGraceRunsOut() {
        let rig = Rig(attachUSB: false)
        rig.hub.registry.offlineGrace = 0.5
        rig.pick()

        rig.dropSilently()
        XCTAssertTrue(spin { !rig.hub.isDeviceAttached })
        XCTAssertEqual(rig.hub.wifiRetrySerial, serial)
        XCTAssertTrue(spin { rig.hub.wifiRetrySerial == nil }, "gives up at the end of the grace")
        _ = spin(0.3) { false }
        let probes = rig.path?.probes ?? 0
        _ = spin(0.4) { false }
        XCTAssertEqual(rig.path?.probes, probes, "no attempts after the grace")
        XCTAssertFalse(rig.hub.isDeviceAttached)
    }

    func testAnAccessProblemIsNotRetried() {
        let rig = Rig(attachUSB: false)
        rig.pick()
        rig.path?.refuse(.tokenRejected)
        XCTAssertTrue(spin { !rig.hub.isDeviceAttached })
        XCTAssertNil(rig.hub.wifiRetrySerial)
        XCTAssertEqual(rig.hub.wifiAccessProblem, .tokenRejected)
    }

    func testAUSBUnplugStartsNoRetry() {
        let rig = Rig()
        rig.unplug()
        _ = spin(0.3) { false }
        XCTAssertNil(rig.hub.wifiRetrySerial)
        XCTAssertEqual(rig.path?.probes ?? 0, 0)
        XCTAssertFalse(rig.hub.isDeviceAttached)
    }

    func testUSBReturningEndsTheRetry() {
        let rig = Rig(attachUSB: false)
        rig.pick()
        rig.dropSilently()
        XCTAssertTrue(spin { rig.hub.wifiRetrySerial == serial })
        rig.plug(generation: 1)
        XCTAssertNil(rig.hub.wifiRetrySerial)
        XCTAssertEqual(rig.hub.attachment?.link, .usb)
    }

    func testPickingAnotherDeviceEndsTheRetry() {
        let rig = Rig(attachUSB: false)
        rig.pick()
        rig.dropSilently()
        XCTAssertTrue(spin { rig.hub.wifiRetrySerial == serial })
        rig.hub.releaseWiFi()
        XCTAssertNil(rig.hub.wifiRetrySerial)
    }
}

// MARK: - 3, 6, 7. Routes, the hub's link at the client, generation

final class WiFiRouteTests: XCTestCase {
    func testRouteLabels() {
        XCTAssertEqual(DSPiDevice(serial: serial, locationID: 1, link: .usb).routeLabel, "via USB (Direct)")
        XCTAssertEqual(DSPiDevice(serial: serial, locationID: 0, link: .wifi).routeLabel, "via Wi-Fi")
        let hub = RemoteHubRef(hubID: "h", hubName: "Studio", handle: 1, kind: .console)
        XCTAssertEqual(DSPiDevice(serial: serial, locationID: 0, hub: hub, link: .wifi).routeLabel, "via Studio (Hub)")
    }

    /// One entry per serial: USB, then this Mac's Wi-Fi, then a hub.
    func testMergeRanksUSBThenOwnWiFiThenHub() {
        let usb = DSPiDevice(serial: serial, locationID: 1, link: .usb)
        let wifi = DSPiDevice(serial: otherSerial, locationID: 0, link: .wifi)
        let ref = RemoteHubRef(hubID: "hub-1", hubName: "Studio", handle: 3)
        let viaHub = [DSPiDevice(serial: serial, locationID: 0, hub: ref, link: .usb),
                      DSPiDevice(serial: otherSerial, locationID: 0, hub: ref, link: .usb)]
        let hub = DiscoveredHub(id: "hub-1", name: "Studio", kind: "console", authMode: "pin", deviceCount: 2,
                                serials: [serial, otherSerial], path: "/dspi/v1", tls: false,
                                host: "192.0.2.10", port: 11915, isManual: false)
        let merged = CompositeTransport.mergeRoutes(local: [usb, wifi], hubs: [hub],
                                                    connected: ["hub-1": viaHub], pinned: nil)
        XCTAssertEqual(merged.map { $0.serial }, [serial, otherSerial])
        XCTAssertEqual(merged[0].routeLabel, "via USB (Direct)")
        XCTAssertEqual(merged[1].routeLabel, "via Wi-Fi")
        XCTAssertFalse(merged[1].isRemote, "the Mac's own Wi-Fi beats the hub")
        XCTAssertEqual(merged[1].routes.map { $0.routeID }, ["local", "hub-1"])
    }

    func testLocalEntriesCarryTheirLinkAndFollowTheBoardOntoWiFi() {
        let rig = Rig(tokens: [serial: token, otherSerial: token], adopt: [serial, otherSerial])
        rig.links.update(discovered: [discovered(serial), discovered(otherSerial, name: "Rack")])
        XCTAssertTrue(spin { rig.transport.availableDevices.count == 2 })
        XCTAssertEqual(rig.transport.availableDevices.map { $0.link }, [.usb, .wifi])
        XCTAssertEqual(rig.transport.availableDevices.map { $0.routeLabel }, ["via USB (Direct)", "via Wi-Fi"])

        rig.unplug()
        rig.links.update(discovered: [discovered(serial), discovered(otherSerial, name: "Rack")])
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .wifi) },
                      "the last board comes back, not the other one")
        XCTAssertTrue(spin { rig.transport.selectedDevice?.link == .wifi })
        XCTAssertEqual(rig.transport.availableDevices.filter { $0.serial == serial }.count, 1)
    }

    /// An advert for a device with no token here is not listed at all.
    func testAnUntokenedAdvertIsNotListed() {
        let rig = Rig(tokens: [serial: token], adopt: [serial, otherSerial], attachUSB: false)
        rig.links.update(discovered: [discovered(otherSerial, name: "Stranger")])
        _ = spin(0.2) { false }
        XCTAssertNil(rig.links.path(forSerial: otherSerial))
        XCTAssertFalse(rig.transport.availableDevices.contains { $0.serial == otherSerial })

        // Reachable another way (USB here), it appears once, on that route.
        let listed = DSPiDevice(serial: otherSerial, locationID: 2)
        rig.usb.availableDevices = [listed]
        XCTAssertTrue(spin { rig.transport.availableDevices.map { $0.serial } == [otherSerial] })
        XCTAssertEqual(rig.transport.availableDevices.first?.link, .usb)
    }

    func testGenerationBumpsOnEveryLinkSwap() {
        let rig = Rig()
        let onUSB = rig.transport.generation
        rig.unplug()
        rig.pick()
        let onWiFi = rig.transport.generation
        XCTAssertNotEqual(onWiFi, onUSB)
        rig.plug(generation: 1)   // the same USB open number
        XCTAssertNotEqual(rig.transport.generation, onWiFi)
        XCTAssertNotEqual(rig.transport.generation, onUSB)
    }

    /// A hub client sees the hub's own link to the board.
    func testARemoteDeviceCarriesTheHubsLink() {
        let fake = LinkClientFake()
        let transport = NetworkTransport(client: fake, hubID: "hub-1", hubName: "Studio",
                                         tokens: LinkTokenStore(service: "t-\(UUID())"), clientName: "T")
        fake.setDevices([LinkDeviceInfo(handle: 1, serial: serial, state: .online, link: .wifi,
                                        protocolVersion: LinkDeviceProtocol(major: 1, minor: 0))])
        transport.bind(serial: serial)
        XCTAssertEqual(transport.availableDevices.first?.link, .wifi)
        XCTAssertEqual(transport.selectedDevice?.link, .wifi)
        XCTAssertTrue(transport.selectedDevice?.isRemote == true)

        fake.setDevices([LinkDeviceInfo(handle: 1, serial: serial, state: .online, link: .usb,
                                        protocolVersion: LinkDeviceProtocol(major: 1, minor: 0))])
        XCTAssertEqual(transport.selectedDevice?.link, .usb, "a device.changed after the hub's failback")
    }
}

// MARK: - 4. No re-sharing

final class WiFiNoReshareTests: XCTestCase {
    private final class Sink {
        private let lock = NSLock()
        private var messages: [LinkMessage] = []
        func receive(_ o: LinkOutbound) {
            if case .text(let d) = o, let m = try? LinkMessage.decode(d) { lock.lock(); messages.append(m); lock.unlock() }
        }
        func deviceList() -> LinkDeviceListBody? {
            lock.lock(); defer { lock.unlock() }
            for m in messages.reversed() {
                if case .ok(let ok) = m, let body = try? ok.decodeBody(LinkDeviceListBody.self) { return body }
            }
            return nil
        }
    }

    func testTheLocalHubSharesItsWiFiDeviceButNeverARemoteOne() throws {
        let rig = Rig(attachUSB: false)
        rig.links.update(discovered: [discovered(serial)])
        rig.hub.selectWiFiDevice(serial: serial)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .wifi) })

        // This Console is also a client of another hub that shares a board.
        let fake = LinkClientFake()
        let composite = CompositeTransport(local: rig.transport, tokens: LinkTokenStore(service: "t-\(UUID())"),
                                           clientName: "T") { fake }
        var open = DiscoveredHub(id: "hub-9", name: "Elsewhere", kind: "console", authMode: "none", deviceCount: 1,
                                 serials: [remoteSerial], path: "/dspi/v1", tls: false,
                                 host: "192.0.2.10", port: 11915, isManual: false)
        open.authMode = "none"
        composite.updateHubs([open])
        let remote = try XCTUnwrap(composite.availableDevices.first { $0.serial == remoteSerial })
        composite.selectDevice(remote)
        fake.setDevices([LinkDeviceInfo(handle: 1, serial: remoteSerial, state: .online, link: .usb)])
        fake.setState(.ready)
        XCTAssertTrue(composite.availableDevices.contains { $0.serial == remoteSerial && $0.isRemote })

        let auth = rig.hub.auth
        auth.authMode = LinkAuthMode.none
        let sink = Sink()
        let handler = LinkSessionHandler(hub: rig.hub, auth: auth, policy: rig.hub.policy, peer: "127.0.0.1") {
            sink.receive($0)
        }
        handler.receiveText(try LinkMessage.helloClient(LinkHelloClient(client: LinkClientInfo(name: "C"))).encoded())
        handler.receiveText(try LinkMessage.deviceList(LinkDeviceListRequest(id: 2)).encoded())
        XCTAssertTrue(linkWaitUntil(2) { sink.deviceList() != nil })
        let listed = try XCTUnwrap(sink.deviceList()).devices
        XCTAssertEqual(listed.map { $0.serial }, [serial], "the Wi-Fi device is shared, the remote one is not")
        XCTAssertEqual(listed.first?.link, .wifi)
        XCTAssertEqual(rig.hub.sharedDeviceSerials, [serial], "nor advertised")
        withExtendedLifetime(composite) {}
    }
}

// MARK: - 5. Poll cap over Wi-Fi

final class WiFiPollCapTests: XCTestCase {
    private final class CountingDevice: HubDevice {
        private let lock = NSLock()
        private var _info: HubDeviceInfo
        private var _count = 0
        init(link: LinkDeviceLink) {
            _info = HubDeviceInfo(serial: serial, platform: 1, firmware: "1.1.7", outputs: 9,
                                  inputs: 8, wireVersion: 30, link: link)
        }
        var info: HubDeviceInfo {
            get { lock.lock(); defer { lock.unlock() }; return _info }
            set { lock.lock(); _info = newValue; lock.unlock() }
        }
        var generation: UInt64 { 0 }
        var isConnected: Bool { true }
        var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
        func execute(_ request: LinkCmdRequest) -> LinkCmdResponse {
            lock.lock(); _count += 1; lock.unlock()
            return LinkCmdResponse(tag: request.tag, status: .ok, payload: Data(count: Int(request.wLength)))
        }
    }

    /// Four distinct read polls per session, 20 Hz each.
    private func requests(_ base: UInt16) -> [(slot: Int, spec: PollScheduler.PollSpec, hz: Double)] {
        (0..<4).map { i in
            (slot: i, spec: PollScheduler.PollSpec(handle: 0, req: VC.MEAS.LEVELS.number, wValue: base + UInt16(i),
                                                   wIndex: VC.MEAS.LEVELS.usbIndex, len: 16), hz: 20)
        }
    }

    private func scheduler(_ device: HubDevice) -> PollScheduler {
        PollScheduler(device: device, policy: LinkPolicy.bundled!, wifiMaxRequestsPerSecond: 50,
                      tickResolution: 0.05, driveWithTimer: false)
    }

    func testAggregateRateOverWiFiIsCappedAcrossSessionsAndGrantsScaleDown() {
        let device = CountingDevice(link: .wifi)
        let sched = scheduler(device)
        defer { sched.stop() }
        let first = sched.subscribe(session: 2, role: .viewer, requests: requests(0))
        XCTAssertEqual(first.map { $0.grantedHz }, [12.5, 12.5, 12.5, 12.5], "80/s asked, 50/s granted")
        let second = sched.subscribe(session: 3, role: .viewer, requests: requests(10))
        XCTAssertEqual(second.map { $0.grantedHz }, [6.25, 6.25, 6.25, 6.25])
        XCTAssertEqual(sched.grantedHz(session: 2, slot: 0), 6.25, "the first session was scaled down too")

        for _ in 0..<40 { sched.tick() }   // two seconds
        XCTAssertLessThanOrEqual(device.count, 100)
        XCTAssertGreaterThanOrEqual(device.count, 96)

        sched.unsubscribeAll(session: 3)
        XCTAssertEqual(sched.grantedHz(session: 2, slot: 0), 12.5, "room again once a session leaves")
    }

    func testSharedPollsCountOnceAndUSBIsUncapped() {
        let device = CountingDevice(link: .usb)
        let sched = scheduler(device)
        defer { sched.stop() }
        _ = sched.subscribe(session: 2, role: .viewer, requests: requests(0))
        _ = sched.subscribe(session: 3, role: .viewer, requests: requests(10))
        XCTAssertEqual(sched.grantedHz(session: 2, slot: 0), 20)
        for _ in 0..<20 { sched.tick() }
        XCTAssertEqual(device.count, 160)

        // The hub swaps the link under the scheduler: the next tick refits.
        device.info.link = .wifi
        sched.tick()
        XCTAssertEqual(sched.grantedHz(session: 3, slot: 1), 6.25)
        let before = device.count
        for _ in 0..<20 { sched.tick() }
        XCTAssertLessThanOrEqual(device.count - before, 51)

        // The same spec from two sessions is one request.
        let shared = CountingDevice(link: .wifi)
        let s2 = scheduler(shared)
        defer { s2.stop() }
        let granted = s2.subscribe(session: 2, role: .viewer, requests: requests(0)).map { $0.grantedHz }
        XCTAssertEqual(s2.subscribe(session: 3, role: .viewer, requests: requests(0)).map { $0.grantedHz }, granted)
        XCTAssertEqual(granted, [12.5, 12.5, 12.5, 12.5])
    }
}

// MARK: - 8. Status feeder

final class WiFiLinkStatusFeederTests: XCTestCase {
    private let selected = CurrentValueSubject<DSPiDevice?, Never>(nil)
    private let attachment = CurrentValueSubject<HubAttachment?, Never>(nil)
    private let liveness = CurrentValueSubject<WiFiLiveness, Never>(.idle)
    private let problem = CurrentValueSubject<WiFiAccessProblem?, Never>(nil)

    private func feeder(_ status: DeviceLinkStatus, notice: TimeInterval = 6) -> DeviceLinkStatusFeeder {
        DeviceLinkStatusFeeder(status: status, inputs: .init(
            selected: selected.eraseToAnyPublisher(), attachment: attachment.eraseToAnyPublisher(),
            liveness: liveness.eraseToAnyPublisher(), accessProblem: problem.eraseToAnyPublisher(),
            wifiHost: { $0 == serial ? "192.0.2.10" : nil }), noticeDuration: notice)
    }

    func testUSBLossThenWiFiIsNoHandoverButReturnToUSBIs() {
        let status = DeviceLinkStatus()
        let f = feeder(status, notice: 0.3)
        selected.send(DSPiDevice(serial: serial, locationID: 1, link: .usb))
        attachment.send(HubAttachment(serial: serial, link: .usb))
        XCTAssertTrue(spin { status.link == .usb })
        XCTAssertFalse(status.viaHub)
        XCTAssertNil(status.notice)
        XCTAssertNil(status.wifiHost)

        attachment.send(nil)   // USB lost: a detach
        XCTAssertTrue(spin { status.link == nil })
        attachment.send(HubAttachment(serial: serial, link: .wifi))
        liveness.send(.online)
        XCTAssertTrue(spin { status.link == .wifi && status.liveness == .online })
        XCTAssertNil(status.notice, "an arrival over Wi-Fi is not a handover")
        XCTAssertEqual(status.wifiHost, "192.0.2.10")
        XCTAssertTrue(status.isWiredOnlyUnavailable)
        XCTAssertFalse(status.firmwareInstallAvailable)
        liveness.send(.degraded)
        XCTAssertTrue(spin { status.liveness == .degraded })

        attachment.send(HubAttachment(serial: serial, link: .usb))
        liveness.send(.idle)
        XCTAssertTrue(spin { status.link == .usb })
        XCTAssertEqual(status.notice, .backOnUSB)
        XCTAssertTrue(spin { status.notice == nil }, "the notice clears on its own")
        XCTAssertEqual(status.liveness, .idle)
        XCTAssertNil(status.wifiHost)
        withExtendedLifetime(f) {}
    }

    func testAccessProblemShowsForTheLocalDeviceAfterTheDrop() {
        let status = DeviceLinkStatus()
        let f = feeder(status)
        attachment.send(HubAttachment(serial: serial, link: .wifi))
        XCTAssertTrue(spin { status.link == .wifi })
        attachment.send(nil)
        problem.send(.tokenRejected)
        XCTAssertTrue(spin { status.accessProblem == .tokenRejected })
        XCTAssertNil(status.link)
        XCTAssertNil(status.notice, "a drop is not a handover")
        withExtendedLifetime(f) {}
    }

    func testADeviceBehindAHubShowsTheHubsLink() {
        let status = DeviceLinkStatus()
        let f = feeder(status)
        attachment.send(HubAttachment(serial: otherSerial, link: .usb))
        problem.send(.controlDisabled)
        let ref = RemoteHubRef(hubID: "hub-1", hubName: "Studio", handle: 1)
        selected.send(DSPiDevice(serial: serial, locationID: 0, hub: ref, link: .wifi))
        XCTAssertTrue(spin { status.viaHub })
        XCTAssertEqual(status.link, .wifi)
        XCTAssertEqual(status.liveness, .idle)
        XCTAssertNil(status.accessProblem, "this Mac's own link problems are not the hub's")
        XCTAssertFalse(status.isAvailable(VC.RADIO.CTRL_CONFIG, set: true))
        XCTAssertFalse(status.firmwareInstallAvailable)

        // The local hub handing its own board over is not news on this view.
        attachment.send(HubAttachment(serial: otherSerial, link: .wifi))
        _ = spin(0.1) { false }
        XCTAssertNil(status.notice)
        withExtendedLifetime(f) {}
    }

    /// The hub's real publishers drive the feeder end to end.
    func testProductionWiringFollowsTheHub() {
        let rig = Rig()
        let composite = CompositeTransport(local: rig.transport, tokens: LinkTokenStore(service: "t-\(UUID())"),
                                           clientName: "T") { LinkClientFake() }
        let status = DeviceLinkStatus()
        let f = DeviceLinkStatusFeeder(status: status, transport: composite, hub: rig.hub)
        XCTAssertTrue(spin { status.link == .usb })
        rig.unplug()
        XCTAssertTrue(spin { status.link == nil })
        rig.links.update(discovered: [discovered(serial)])
        XCTAssertTrue(spin { status.link == .wifi && status.liveness == .online })
        XCTAssertNil(status.notice)
        XCTAssertEqual(status.wifiHost, "127.0.0.1")
        rig.path?.refuse(.controlDisabled)
        XCTAssertTrue(spin { status.accessProblem == .controlDisabled })
        withExtendedLifetime(f) {}
    }
}

// MARK: - Command set over a Wi-Fi attachment

final class WiFiHubCommandSetTests: XCTestCase {
    /// Settings > Wireless gates on RADIO.STATUS: over Wi-Fi the hub reads the board's own pages.
    func testHubTransportReadsTheWiFiBoardsCommandSet() {
        let rig = Rig(attachUSB: false)
        rig.links.update(discovered: [discovered(serial)])
        rig.hub.selectWiFiDevice(serial: serial)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .wifi) })
        rig.path?.responder = { req in
            guard VendorCommand(req.commandID) == VC.SYS.PAGE_COMMANDS else { return nil }
            return LinkCmdResponse(tag: req.tag, status: .ok, payload: registryBitmap(page: UInt8(req.wValue)))
        }
        XCTAssertNil(rig.transport.implements(VC.RADIO.STATUS, set: false), "unknown until read")
        var done = false
        DispatchQueue.global().async { rig.transport.prepareCapabilities(); DispatchQueue.main.async { done = true } }
        XCTAssertTrue(spin(5) { done })
        XCTAssertEqual(rig.transport.implements(VC.RADIO.STATUS, set: false), true)
        XCTAssertEqual(rig.transport.implements(VC.RADIO.BT_AUDIO_STATUS, set: false), true)
        XCTAssertEqual(rig.transport.implements(VC.SYS.SERIAL, set: true), false)
        XCTAssertTrue(rig.path?.executed.contains { VendorCommand($0.commandID) == VC.SYS.PAGE_COMMANDS } == true)
    }
}

// MARK: - Idle auto-connect

/// A board that comes up on the network while nothing is connected is
/// connected without a click, as a plugged-in USB board would be.
final class WiFiIdleAutoConnectTests: XCTestCase {
    private func sighting(_ s: String, sources: Set<WiFiAdvert.Source> = [.discover],
                          open: Bool = false, holder: WiFiHolder? = nil) -> WiFiDiscoveredDevice {
        WiFiDiscoveredDevice(id: "sn:\(s)", serial: s, mac: nil, host: "127.0.0.1", port: WiFiTuning.defaultPort,
                             name: "Living Room", platform: 1, firmware: nil, vendorMajor: 1, wireVersion: 1,
                             tokenProvisioned: true, bonjourInstance: "Living Room", sources: sources,
                             lastSeen: Date(), control: WiFiControlAdvert(openMode: open, holder: holder))
    }

    private func settle(_ t: TimeInterval = 0.4) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }

    func testABoardAnsweringDiscoverWhileIdleIsConnected() {
        let rig = Rig(attachUSB: false)
        XCTAssertFalse(rig.hub.isDeviceAttached)
        rig.links.update(discovered: [sighting(serial)])
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .wifi) })
        XCTAssertTrue(rig.transport.isConnected)
        XCTAssertEqual(rig.transport.selectedDevice?.serial, serial)
        XCTAssertEqual(rig.path?.wantsNotifications, true)
    }

    func testABonjourOnlySightingIsNotContacted() {
        let rig = Rig(attachUSB: false)
        rig.links.update(discovered: [sighting(serial, sources: [.bonjour])])
        settle()
        XCTAssertEqual(rig.path?.probes ?? 0, 0, "a stale advert is no sign the board is up")
        XCTAssertFalse(rig.hub.isDeviceAttached)
    }

    /// The real sequence: a Bonjour record outlives the power cut, so the
    /// list never changes; the first DISCOVER answer is what connects.
    func testAStaleBonjourListingThenADiscoverAnswerConnects() {
        let rig = Rig(attachUSB: false)
        rig.links.update(discovered: [sighting(serial, sources: [.bonjour])])
        rig.links.update(discovered: [sighting(serial, sources: [.bonjour])])
        settle(0.2)
        XCTAssertFalse(rig.hub.isDeviceAttached)
        rig.links.update(discovered: [sighting(serial, sources: [.bonjour, .discover])])
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .wifi) })
    }

    /// A USB unplug is a disconnect; the board reconnects only by answering, as any board would.
    func testAfterAUSBUnplugTheBoardAnsweringDiscoverReconnects() {
        let rig = Rig()
        rig.unplug()
        XCTAssertFalse(rig.hub.isDeviceAttached)
        XCTAssertNil(rig.hub.wifiRetrySerial)
        rig.links.update(discovered: [sighting(serial, sources: [.bonjour, .discover])])
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .wifi) })
    }

    /// An unplug waits for nothing: another board answering takes over at once.
    func testAfterAnUnplugAnotherBoardOnWiFiConnectsAtOnce() {
        let rig = Rig(tokens: [serial: token, otherSerial: token], adopt: [serial, otherSerial])
        rig.unplug()
        rig.links.update(discovered: [sighting(otherSerial)])
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: otherSerial, link: .wifi) })
    }

    /// A board Console restarted is waited for: another board answering meanwhile
    /// does not take over until the wait runs out.
    func testAnotherBoardWaitsWhileARestartedBoardIsExpectedBack() {
        let rig = Rig(tokens: [serial: token, otherSerial: token], adopt: [serial, otherSerial])
        rig.hub.expectedReturnWindow = 0.5
        let other = rig.links.path(forSerial: otherSerial) as? FakeWiFiPath
        rig.hub.expectReturn(of: serial)
        rig.unplug()
        rig.links.update(discovered: [sighting(otherSerial)])
        settle(0.2)
        XCTAssertFalse(rig.hub.isDeviceAttached)
        XCTAssertEqual(other?.probes ?? 0, 0)

        XCTAssertTrue(spin { rig.hub.awaitedSerial == nil })
        rig.links.update(discovered: [sighting(otherSerial)])
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: otherSerial, link: .wifi) })
    }

    /// A person moved on while the board was away: it waits in the list, on any link.
    func testAReturningBoardDoesNotTakeOverAPick() {
        let rig = Rig(tokens: [serial: token, otherSerial: token], adopt: [serial, otherSerial])
        rig.unplug()
        rig.hub.selectWiFiDevice(serial: otherSerial)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: otherSerial, link: .wifi) })

        rig.links.update(discovered: [sighting(serial), sighting(otherSerial)])
        settle()
        XCTAssertEqual(rig.path?.probes ?? 0, 0, "the returning board is not contacted")

        let listed = DSPiDevice(serial: serial, locationID: 1)
        rig.usb.availableDevices = [listed]
        rig.usb.selectedDevice = listed
        rig.hub.usbConnectionChanged(connected: true, generation: 2)
        settle()
        XCTAssertEqual(rig.hub.attachment, HubAttachment(serial: otherSerial, link: .wifi))
        XCTAssertEqual(rig.transport.selectedDevice?.serial, otherSerial)
        XCTAssertTrue(rig.transport.availableDevices.contains { $0.serial == serial }, "listed, waiting")
    }

    func testABoardAnotherControllerHoldsIsNotContactedAndRaisesNoPrompt() {
        let rig = Rig(attachUSB: false)
        let studio = WiFiHolder(clientID: Data([2, 2, 2, 2, 2, 2, 2, 2]), name: "Studio Mac")
        rig.links.update(discovered: [sighting(serial, holder: studio)])
        settle()
        XCTAssertEqual(rig.path?.probes ?? 0, 0)
        XCTAssertNil(rig.hub.wifiConflict)
        XCTAssertFalse(rig.hub.isDeviceAttached)
    }

    func testABoardThatRefusedThisMacIsNeverAutoConnected() {
        let rig = Rig(attachUSB: false)
        rig.path?.refuse(.controlTaken(by: "Studio Mac"))
        let probes = rig.path?.probes ?? 0
        rig.links.update(discovered: [sighting(serial)])
        rig.links.update(discovered: [sighting(serial)])
        settle()
        XCTAssertEqual(rig.path?.probes, probes)
        XCTAssertFalse(rig.hub.isDeviceAttached)
    }

    func testAnOpenUSBBoardBlocksAutoConnect() {
        let rig = Rig(attachUSB: false)
        rig.usb.availableDevices = [DSPiDevice(serial: otherSerial, locationID: 1)]
        rig.hub.usbDeviceFactory = { _ in nil }
        rig.hub.stopsProbing = { _ in true }   // a legacy board, open but never attached
        rig.hub.usbConnectionChanged(connected: true, generation: 1)
        rig.links.update(discovered: [sighting(serial)])
        settle()
        XCTAssertEqual(rig.path?.probes ?? 0, 0, "the board on USB keeps the view")
        XCTAssertFalse(rig.hub.isDeviceAttached)
    }

    func testUSBPluggedDuringTheAttemptWins() {
        let rig = Rig(attachUSB: false)
        rig.path?.answers = false
        rig.links.update(discovered: [sighting(serial)])
        XCTAssertTrue(spin { (rig.path?.probes ?? 0) == 1 })
        rig.plug(generation: 1)
        settle()
        XCTAssertEqual(rig.hub.attachment, HubAttachment(serial: serial, link: .usb))
    }

    func testAFailedAttemptIsSilentAndWaitsOutTheCooldown() {
        let rig = Rig(attachUSB: false)
        rig.hub.wifiAutoConnectCooldown = 1.5
        rig.path?.answers = false
        rig.links.update(discovered: [sighting(serial)])
        XCTAssertTrue(spin { (rig.path?.probes ?? 0) == 1 })
        settle(0.6)   // well past the 0.2 s connect window
        XCTAssertNil(rig.transport.errorMessage, "no error for an attempt nobody asked for")
        rig.links.update(discovered: [sighting(serial)])
        settle(0.1)
        XCTAssertEqual(rig.path?.probes, 1, "inside the cooldown")

        rig.path?.answers = true
        settle(1.5)
        rig.links.update(discovered: [sighting(serial)])
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .wifi) })
    }

    private func remember(_ s: String, in rig: Rig) {
        let defaults = UserDefaults(suiteName: "wifi-auto-\(UUID().uuidString)")!
        defaults.set(s, forKey: LinkHub.lastAttachedKey)
        rig.hub.lastAttachedDefaults = defaults
    }

    /// An open-mode board may be anyone's on a shared network.
    func testAnOpenModeBoardIsNotTakenUnlessItWasTheLastAttached() {
        let rig = Rig(tokens: [:], adopt: [], attachUSB: false)
        rig.links.update(discovered: [sighting(serial, open: true)])
        settle()
        XCTAssertEqual(rig.path?.probes ?? 0, 0)
        XCTAssertFalse(rig.hub.isDeviceAttached)
    }

    func testTheLastAttachedOpenModeBoardIsConnected() {
        let rig = Rig(tokens: [:], adopt: [], attachUSB: false)
        remember(serial, in: rig)
        rig.links.update(discovered: [sighting(serial, open: true)])
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .wifi) })
    }

    func testAnAdoptedBoardConnectsWhileAStrangersOpenOneIsLeftAlone() {
        let rig = Rig(tokens: [otherSerial: token], adopt: [otherSerial], attachUSB: false)
        rig.links.update(discovered: [sighting(serial, open: true), sighting(otherSerial)])
        XCTAssertTrue(spin { rig.hub.isDeviceAttached })
        XCTAssertEqual(rig.hub.attachment, HubAttachment(serial: otherSerial, link: .wifi))
        XCTAssertEqual((rig.links.path(forSerial: serial) as? FakeWiFiPath)?.probes ?? 0, 0)
    }

    func testTheLastAttachedBoardIsWaitedForThroughOneMiss() {
        let rig = Rig(tokens: [serial: token, otherSerial: token], adopt: [serial, otherSerial], attachUSB: false)
        remember(otherSerial, in: rig)
        rig.hub.wifiAutoConnectCooldown = 5
        let preferred = rig.links.path(forSerial: otherSerial) as? FakeWiFiPath
        preferred?.answers = false
        rig.links.update(discovered: [sighting(serial), sighting(otherSerial)])
        XCTAssertTrue(spin { (preferred?.probes ?? 0) == 1 })
        settle(0.5)   // the miss is recorded
        rig.links.update(discovered: [sighting(serial), sighting(otherSerial)])
        settle()
        XCTAssertFalse(rig.hub.isDeviceAttached, "the other board does not take its place")
        XCTAssertEqual(rig.path?.probes ?? 0, 0)
    }

    /// A click on the red dot while an automatic attempt runs on the same
    /// path: the superseded attempt must not stop the path under the click.
    func testAClickDuringAnAutoAttemptIsNotUndone() {
        let rig = Rig(attachUSB: false)
        rig.hub.wifiConnectWindow = 0.6
        rig.path?.answers = false
        rig.links.update(discovered: [sighting(serial)])
        XCTAssertTrue(spin { (rig.path?.probes ?? 0) == 1 })
        settle(0.3)
        let stops = rig.path?.stops ?? 0
        rig.hub.selectWiFiDevice(serial: serial)   // still pending: the board does not answer yet
        settle(0.45)   // the auto attempt's window has closed; the click's has not
        XCTAssertEqual(rig.hub.wifiFocus, serial, "the click is still in flight")
        XCTAssertEqual(rig.path?.stops, stops, "the superseded attempt left the path running")
    }

    func testAnAttemptThatFinishesAfterTheGateClosesIsDropped() {
        let rig = Rig(attachUSB: false)
        var calls = 0
        rig.hub.wifiAutoConnectAllowed = { calls += 1; return calls == 1 }   // closes mid-attempt
        rig.links.update(discovered: [sighting(serial)])
        XCTAssertTrue(spin { (rig.path?.probes ?? 0) == 1 })
        settle()
        XCTAssertFalse(rig.hub.isDeviceAttached)
        XCTAssertGreaterThan(rig.path?.stops ?? 0, 0, "the path is stopped again")
    }

    func testTheGateStopsAutoConnect() {
        let rig = Rig(attachUSB: false)
        rig.hub.wifiAutoConnectAllowed = { false }   // a remote a person picked is active
        rig.links.update(discovered: [sighting(serial)])
        settle()
        XCTAssertEqual(rig.path?.probes ?? 0, 0)
        XCTAssertFalse(rig.hub.isDeviceAttached)
    }
}
