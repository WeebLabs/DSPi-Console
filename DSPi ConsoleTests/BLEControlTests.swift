//
//  BLEControlTests.swift
//  DSPi ConsoleTests
//
//  BLE control (firmware ble_control_spec.md): fragment framing against the
//  spec's worked examples, the shared UDP engine over a fake BLE link bridged
//  to the Wi-Fi fake device, the hub's link order and handover, and identity.
//  No radio: CoreBluetooth sits behind BLECentral.
//

import XCTest
import Combine
@testable import DSPi_Console

// MARK: - Fake radio

/// A BLE central with no radio.  Connections are bridged to a WiFiFakeDevice
/// over loopback UDP, so the firmware fake plays the device on both links.
final class FakeBLECentral: BLECentral {
    var state: BLERadioState
    var onStateChange: ((BLERadioState) -> Void)?
    var onSighting: ((BLESighting) -> Void)?
    /// Data bytes per fragment: the write limit less the header (19 at MTU 23, 243 at MTU 247).
    var fragmentData = BLEControl.minFragmentData
    /// Where each peripheral's bridge sends messages; a peripheral with none never connects.
    var devicePorts: [UUID: UInt16] = [:]
    private let lock = NSLock()
    private var _connects = 0
    private var _scanning = false
    private(set) var connections: [FakeBLEConnection] = []

    init(state: BLERadioState = .poweredOn) { self.state = state }

    var connects: Int { lock.lock(); defer { lock.unlock() }; return _connects }
    var scanning: Bool { lock.lock(); defer { lock.unlock() }; return _scanning }

    func startScan() { lock.lock(); _scanning = true; lock.unlock() }
    func stopScan() { lock.lock(); _scanning = false; lock.unlock() }

    func connect(_ id: UUID, timeout: TimeInterval, events: BLEConnectionEvents) -> BLEConnection? {
        guard state == .poweredOn, let port = devicePorts[id] else { return nil }
        lock.lock(); _connects += 1; lock.unlock()
        let c = FakeBLEConnection(id: id, port: port, fragmentData: fragmentData, events: events)
        connections.append(c)
        return c
    }

    /// An advertisement from `id`, as CoreBluetooth reports one.
    func sight(_ id: UUID, name: String? = "DSPi", rssi: Int = -50) {
        onSighting?(BLESighting(id: id, name: name, rssi: rssi, seenAt: Date()))
    }
}

/// One fake connection: joins written fragments into requests for the UDP fake
/// and splits its replies into notifications, as the firmware's GATT layer does.
final class FakeBLEConnection: BLEConnection {
    let peripheralID: UUID
    let fragmentData: Int
    private let events: BLEConnectionEvents
    private let carrier: UDPCarrier
    private let q = DispatchQueue(label: "fake.ble.connection")
    private var requests = BLEReassembler()
    private var closed = false
    private var ready = false
    private let lock = NSLock()
    private var _writes: [Data] = []
    private var _confirmed = 0

    init(id: UUID, port: UInt16, fragmentData: Int, events: BLEConnectionEvents) {
        peripheralID = id
        self.fragmentData = fragmentData
        self.events = events
        carrier = UDPCarrier(host: "127.0.0.1", port: port)
        carrier.open(on: q, events: ControlCarrierEvents(
            opened: { [weak self] in
                guard let self, !self.ready, !self.closed else { return }
                self.ready = true
                self.events.ready()
            },
            received: { [weak self] message in
                guard let self, !self.closed else { return }
                for f in BLEFraming.fragments(of: message, dataPerFragment: self.fragmentData) {
                    self.events.notified(f)
                }
            },
            lost: {}))
    }

    /// Every fragment written, in order.
    var writes: [Data] { lock.lock(); defer { lock.unlock() }; return _writes }
    /// Writes made with a response (BYE's last fragment).
    var confirmed: Int { lock.lock(); defer { lock.unlock() }; return _confirmed }
    var isClosed: Bool { q.sync { closed } }

    func write(_ fragments: [Data], confirmLast: Bool, written: (() -> Void)?) {
        q.async { [self] in
            guard !closed else { written?(); return }
            lock.lock()
            _writes += fragments
            if confirmLast { _confirmed += 1 }
            lock.unlock()
            for (i, f) in fragments.enumerated() {
                guard let m = requests.feed(f) else { continue }
                // A write with response is acknowledged once the device has the message.
                if confirmLast, i == fragments.count - 1 {
                    carrier.sendFinal(m) { written?() }
                    return
                }
                carrier.send(m)
            }
            written?()
        }
    }

    func cancel() { q.async { [self] in close() } }

    /// The link drops, as a supervision timeout would.
    func drop() { q.async { [self] in close() } }

    private func close() {
        guard !closed else { return }
        closed = true
        carrier.close()
        events.closed()
    }
}

// MARK: - Framing

final class BLEFramingTests: XCTestCase {
    private func bytes(_ hex: String) -> Data {
        Data(hex.split(separator: " ").map { UInt8($0, radix: 16)! })
    }

    /// SYS.PLATFORM GET, seq 1, open mode (spec 9.6).
    private var platformRequest: Data { bytes("A5 02 01 00 00 00 00 00 00 00 00 00 20 00 00 00 00 01 07 00") }

    func testThePlatformRequestIsTheSameDatagramAsOverUDP() {
        XCTAssertEqual(VC.SYS.PLATFORM.number, 0x20)
        let encoded = WiFiWire.Request(type: .get, seq: 1, token: Data(), bRequest: VC.SYS.PLATFORM.number,
                                       wValue: 0, wIndex: WiFiWire.wireIndex(VC.SYS.PLATFORM.usbIndex),
                                       wLength: 7).encode()
        XCTAssertEqual(encoded, platformRequest)
    }

    func testOneFragmentAtMTU247() {
        let f = BLEFraming.fragments(of: platformRequest, dataPerFragment: 247 - 3 - 1)
        XCTAssertEqual(f, [bytes("C0 A5 02 01 00 00 00 00 00 00 00 00 00 20 00 00 00 00 01 07 00")])
    }

    func testTwoFragmentsAtMTU23() {
        let f = BLEFraming.fragments(of: platformRequest, dataPerFragment: 19)
        XCTAssertEqual(f, [bytes("80 A5 02 01 00 00 00 00 00 00 00 00 00 20 00 00 00 00 01 07"), bytes("41 00")])
    }

    func testHelloAtMTU23IsThreeWrites() {
        let writes = [
            bytes("80 A5 20 02 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 21"),
            bytes("01 00 11 22 33 44 55 66 77 88 43 6F 6E 73 6F 6C 65 00 00 00"),
            bytes("42" + String(repeating: " 00", count: 15)),
        ]
        let message = writes.reduce(Data()) { $0 + $1.dropFirst() }
        XCTAssertEqual(BLEFraming.fragments(of: message, dataPerFragment: 19), writes)
        var r = BLEReassembler()
        XCTAssertNil(r.feed(writes[0]))
        XCTAssertNil(r.feed(writes[1]))
        XCTAssertEqual(r.feed(writes[2]), message)
    }

    func testRepliesReassembleAtEitherMTU() {
        var r = BLEReassembler()
        XCTAssertEqual(r.feed(bytes("C0 A5 82 01 00 00 00 07 00 00 01 17 04 01 07 03")),
                       bytes("A5 82 01 00 00 00 07 00 00 01 17 04 01 07 03"))
        XCTAssertEqual(r.feed(bytes("C0 A5 A0 02 00 00 00 00 00")), bytes("A5 A0 02 00 00 00 00 00"))
    }

    /// The 105-byte DISCOVER reply at MTU 23 comes as six notifications (spec 9.8).
    func testDiscoverReplyIsSixNotificationsAtMTU23() {
        let message = Data((0..<105).map { UInt8($0) })
        let f = BLEFraming.fragments(of: message, dataPerFragment: 19)
        XCTAssertEqual(f.map { $0.first! }, [0x80, 0x01, 0x02, 0x03, 0x04, 0x45])
        var r = BLEReassembler()
        let out = f.compactMap { r.feed($0) }
        XCTAssertEqual(out, [message])
    }

    func testEveryFragmentFitsTheWriteLimitAtSeveralMTUs() {
        let message = Data((0..<BLEControl.maxMessage).map { UInt8(truncatingIfNeeded: $0 * 7) })
        for mtu in [23, 27, 64, 100, 185, 247, 517] {
            let data = mtu - 3 - 1
            let f = BLEFraming.fragments(of: message, dataPerFragment: data)
            XCTAssertTrue(f.allSatisfy { $0.count <= mtu - 3 }, "MTU \(mtu)")
            var r = BLEReassembler()
            XCTAssertEqual(f.compactMap { r.feed($0) }, [message], "MTU \(mtu)")
        }
    }

    func testTheIndexWrapsAfterSixtyFour() {
        let message = Data((0..<200).map { UInt8(truncatingIfNeeded: $0) })
        let f = BLEFraming.fragments(of: message, dataPerFragment: 2)
        XCTAssertEqual(f[64].first! & BLEFraming.indexMask, 0)
        var r = BLEReassembler()
        XCTAssertEqual(f.compactMap { r.feed($0) }, [message])
    }

    func testAGapDiscardsTheMessage() {
        let f = BLEFraming.fragments(of: Data(count: 60), dataPerFragment: 19)
        var r = BLEReassembler()
        XCTAssertNil(r.feed(f[0]))
        XCTAssertNil(r.feed(f[2]))
        XCTAssertNil(r.feed(f[3]))
        XCTAssertEqual(r.discarded, 2, "the gap, then a fragment with no first")
    }

    func testANewFirstFragmentDiscardsThePartialOne() {
        let a = BLEFraming.fragments(of: Data(repeating: 1, count: 40), dataPerFragment: 19)
        let b = BLEFraming.fragments(of: Data(repeating: 2, count: 10), dataPerFragment: 19)
        var r = BLEReassembler()
        XCTAssertNil(r.feed(a[0]))
        XCTAssertEqual(r.feed(b[0]), Data(repeating: 2, count: 10))
        XCTAssertEqual(r.discarded, 1)
        XCTAssertNil(r.feed(a[1]), "the rest of the cut-off message is dropped")
    }

    func testARepeatedNotificationOfAWholeMessageIsHarmless() {
        let f = BLEFraming.fragments(of: Data([1, 2, 3]), dataPerFragment: 19)
        var r = BLEReassembler()
        XCTAssertEqual(r.feed(f[0]), Data([1, 2, 3]))
        XCTAssertEqual(r.feed(f[0]), Data([1, 2, 3]), "the engine drops the repeat by seq")
    }

    func testTimingsFollowTheSpec() {
        let t = UDPControlTuning.bluetooth
        XCTAssertEqual(t.resendSchedule.first, 1)
        XCTAssertGreaterThanOrEqual(t.telemetryInterval, 0.25)
        XCTAssertGreaterThanOrEqual(t.pollFloor, 0.25)
        XCTAssertEqual(t.chunkSize, 256)
        XCTAssertTrue(t.singleFlight)
        XCTAssertLessThan(t.helloInterval, 30, "HELLO keeps the device's 30 s idle timer from firing")
        XCTAssertLessThan(t.reclaimAfter + BLETuning.reliableBudget, 10, "under the holder lapse")
    }
}

// MARK: - Engine over a fake BLE link

final class BLEEngineTests: XCTestCase {
    private static let serial = "0123456789ABCDEF"
    private var fakes: [WiFiFakeDevice] = []
    private var links: [WiFiDeviceLink] = []

    override func tearDown() {
        links.forEach { $0.stop() }
        links.removeAll()
        fakes.forEach { $0.stop() }
        fakes.removeAll()
        super.tearDown()
    }

    private func fast(_ resend: TimeInterval = 0.2) -> UDPControlTuning {
        var t = UDPControlTuning.bluetooth
        t.resendSchedule = [resend, resend, resend]
        t.helloInterval = 60
        t.livenessCheckInterval = 0.05
        t.busyRetryDelay = 0.01
        return t
    }

    private func setup(fragmentData: Int = BLEControl.minFragmentData, tuning: UDPControlTuning? = nil,
                       identity: WiFiClientIdentity? = nil)
        throws -> (WiFiFakeDevice, WiFiDeviceLink, FakeBLECentral) {
        let token = WiFiFakeDevice.randomToken()
        let fake = try WiFiFakeDevice(token: token)
        fakes.append(fake)
        let central = FakeBLECentral()
        central.fragmentData = fragmentData
        let id = UUID()
        central.devicePorts[id] = fake.port
        let engine = UDPControlLink(carrier: BLECarrier(peripheralID: id, central: central, connectTimeout: 2),
                                    token: token, identity: identity, tuning: tuning ?? fast())
        let link = WiFiDeviceLink(serial: Self.serial, engine: engine, link: .ble)
        links.append(link)
        return (fake, link, central)
    }

    private func get(_ cmd: VendorCommand, value: UInt16 = 0, length: Int) -> LinkCmdRequest {
        LinkCmdRequest(tag: 7, handle: 0, direction: .get, bRequest: cmd.number, wValue: value,
                       wIndex: cmd.usbIndex, wLength: UInt16(length))
    }

    private func set(_ cmd: VendorCommand, value: UInt16 = 0, _ payload: Data) -> LinkCmdRequest {
        LinkCmdRequest(tag: 9, handle: 0, direction: .set, bRequest: cmd.number, wValue: value,
                       wIndex: cmd.usbIndex, payload: payload)
    }

    func testAGetOverBLEAnswersAsOverWiFiAndTheLinkSaysBLE() throws {
        let (fake, link, central) = try setup()
        let r = link.execute(get(VC.SYS.PLATFORM, length: 7))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(r.payload, fake.platformReply.prefix(7))
        XCTAssertEqual(link.info.link, .ble)
        XCTAssertEqual(link.linkKind, .ble)
        XCTAssertEqual(central.connects, 1)
        XCTAssertTrue(central.connections[0].writes.allSatisfy { $0.count <= BLEControl.minFragmentData + 1 })
    }

    func testOneRequestInFlightEvenForDisplayPolls() throws {
        let (fake, link, _) = try setup()
        fake.replyDelay = 0.03
        let group = DispatchGroup()
        for i in 0..<8 {
            DispatchQueue.global().async(group: group) {
                if i % 2 == 0 {
                    _ = link.execute(self.get(VC.SYS.PLATFORM, length: 7))
                } else {
                    _ = link.executePoll(self.get(VC.MEAS.LEVELS, value: UInt16(i), length: 4))
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertGreaterThanOrEqual(fake.requestCount, 4)
        XCTAssertEqual(fake.overlapViolations, 0, "BLE carries one request at a time")
    }

    func testALostRequestIsResentOnTheSameSeq() throws {
        let (fake, link, _) = try setup()
        _ = link.execute(get(VC.SYS.PLATFORM, length: 7))
        let before = try XCTUnwrap(fake.received.last?.request.seq)
        fake.dropNextRequests(1)
        let r = link.execute(get(VC.SYS.PLATFORM, length: 7))
        XCTAssertEqual(r.status, .ok)
        let seq = try XCTUnwrap(fake.received.last?.request.seq)
        XCTAssertEqual(seq, before &+ 1, "the resend reused the lost request's seq")
        XCTAssertEqual(fake.executions(seq: seq), 1)
    }

    func testDisplayPollsOfOneReadGoOutAtMostEvery250ms() throws {
        let (fake, link, _) = try setup()
        let poll = get(VC.MEAS.LEVELS, length: 4)
        for _ in 0..<5 { XCTAssertEqual(link.executePoll(poll).status, .ok) }
        XCTAssertEqual(fake.gets(of: VC.MEAS.LEVELS), 1)
        Thread.sleep(forTimeInterval: BLETuning.pollFloor + 0.05)
        XCTAssertEqual(link.executePoll(poll).status, .ok)
        XCTAssertEqual(fake.gets(of: VC.MEAS.LEVELS), 2)
    }

    func testBulkGetMovesIn256ByteChunks() throws {
        let (fake, link, central) = try setup(fragmentData: 243)
        let blob = WiFiFakeDevice.patternBlob(1000)
        fake.bulkBlob = blob
        let r = link.execute(get(VC.STORE.ALL_PARAMS, length: 1000))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(r.payload, blob)
        let chunks = fake.received.filter { $0.command == VC.STORE.ALL_PARAMS_CHUNK }
        XCTAssertEqual(chunks.map { Int($0.request.wValue) }, [0, 256, 512, 768])
        XCTAssertEqual(chunks.map { Int($0.request.wLength) }, [256, 256, 256, 232])
        XCTAssertTrue(central.connections[0].writes.allSatisfy { $0.count <= 244 })
    }

    func testBulkSetRestartsFromZeroWhenTheChunkSessionWentStale() throws {
        let (fake, link, _) = try setup()
        fake.bulkBlob = Data(count: 1000)
        let image = WiFiFakeDevice.patternBlob(1000)
        fake.forceStatus(LinkStatus.vcState.rawValue) {
            $0.command == VC.STORE.ALL_PARAMS_CHUNK && $0.request.type == .set && $0.request.wValue == 512
        }
        let r = link.execute(set(VC.STORE.ALL_PARAMS, image))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(fake.committedBulkSet, image)
        let offsets = fake.received.filter { $0.command == VC.STORE.ALL_PARAMS_CHUNK }.map { Int($0.request.wValue) }
        XCTAssertEqual(offsets, [0, 256, 512, 0, 256, 512, 768])
        XCTAssertTrue(fake.received.allSatisfy { $0.request.payload.count <= BLEControl.chunkSize })
    }

    func testADroppedLinkGoesOfflineAtOnce() throws {
        let (_, link, central) = try setup()
        XCTAssertEqual(link.execute(get(VC.SYS.PLATFORM, length: 7)).status, .ok)
        central.connections[0].drop()
        let deadline = Date().addingTimeInterval(2)
        while link.liveness != .offline, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(link.liveness, .offline)
    }

    func testByeGoesOutWithAResponseBeforeTheDisconnect() throws {
        let identity = WiFiClientIdentity(clientID: Data([1, 2, 3, 4, 5, 6, 7, 8]), name: "Console")
        let (fake, link, central) = try setup(identity: identity)
        link.wantsNotifications = true
        let deadline = Date().addingTimeInterval(3)
        while !fake.hasPeer, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(fake.hasPeer, "HELLO over BLE made this Mac the holder")
        link.release(wait: 1)
        XCTAssertEqual(central.connections[0].confirmed, 1)
        XCTAssertTrue(central.connections[0].isClosed)
        let end = Date().addingTimeInterval(2)
        while fake.releases == 0, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(fake.releases, 1, "the device took BYE before the link closed")
    }

    func testBluetoothOffMeansNoConnection() throws {
        let (_, link, central) = try setup()
        central.state = .poweredOff
        let r = link.execute(get(VC.SYS.PLATFORM, length: 7))
        XCTAssertNotEqual(r.status, .ok)
        XCTAssertEqual(central.connects, 0)
    }
}

// MARK: - Link order, handover and identity

final class BLELinkTests: XCTestCase {
    private static let serial = "0123456789ABCDEF"
    private static let token = Data(repeating: 0x5A, count: 8)
    private let peripheral = UUID()
    private var suites: [String] = []

    override func tearDown() {
        for s in suites { UserDefaults().removePersistentDomain(forName: s) }
        suites = []
        super.tearDown()
    }

    private func defaults() -> UserDefaults {
        let suite = "ble-link-\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func spin(_ timeout: TimeInterval = 3, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private struct Rig {
        let hub: LinkHub
        let usb: USBDevice
        let transport: HubTransport
        let wifiLinks: WiFiLinkCoordinator
        var wifi: FakeWiFiPath? { wifiLinks.path(forSerial: BLELinkTests.serial) as? FakeWiFiPath }
    }

    private func makeRig(attachUSB: Bool = true) -> Rig {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("ble-link-\(UUID().uuidString).json"))
        let hub = LinkHub(usb: usb, policy: LinkPolicy.bundled ?? .empty, auth: auth)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        hub.wifiConnectWindow = 0.5
        hub.bleConnectWindow = 0.5
        let records = WiFiDeviceRecords(defaults: defaults())
        records.save(WiFiDeviceRecord(serial: Self.serial, mac: "02:00:00:00:00:01", port: WiFiTuning.defaultPort,
                                      lastHost: "127.0.0.1", adoptedAt: Date()))
        let links = WiFiLinkCoordinator(records: records, hasToken: { _ in true }, token: { _ in Self.token },
                                        makePath: { serial, _, _, _ in FakeWiFiPath(serial: serial) })
        links.recordsChanged()
        hub.wifiLinks = links
        let transport = HubTransport(hub: hub, usb: usb)
        let board = LinkFakeDevice(serial: Self.serial)
        hub.usbDeviceFactory = { _ in board }
        let rig = Rig(hub: hub, usb: usb, transport: transport, wifiLinks: links)
        if attachUSB { plugBack(rig, generation: 1) }
        return rig
    }

    /// A BLE coordinator whose unit is known, advertising, and has a fake path.
    private func makeBLE(state: BLERadioState = .poweredOn, hasToken: Bool = true,
                         identify: BLELinkCoordinator.Identifier? = nil)
        -> (BLELinkCoordinator, FakeBLECentral, LinkLockedBox<FakeWiFiPath>, BLEDeviceRecords) {
        let central = FakeBLECentral(state: state)
        let records = BLEDeviceRecords(defaults: defaults())
        let made = LinkLockedBox<FakeWiFiPath>()
        let c = BLELinkCoordinator(records: records, hasToken: { _ in hasToken },
                                   token: { _ in hasToken ? Self.token : nil },
                                   makeCentral: { central },
                                   makePath: { serial, _, _ in
                                       let p = FakeWiFiPath(serial: serial, link: .ble)
                                       made.add(p)
                                       return p
                                   },
                                   identifier: identify ?? { _, done in done(nil) })
        return (c, central, made, records)
    }

    private func knownBLE(state: BLERadioState = .poweredOn)
        -> (BLELinkCoordinator, FakeBLECentral, LinkLockedBox<FakeWiFiPath>) {
        let (c, central, made, records) = makeBLE(state: state)
        records.update(serial: Self.serial) {
            $0.peripheralID = peripheral
            $0.controlOn = true
        }
        c.activate()
        central.sight(peripheral)
        return (c, central, made)
    }

    private func unplug(_ rig: Rig) {
        rig.usb.availableDevices = []
        rig.usb.selectedDevice = nil
        rig.hub.usbConnectionChanged(connected: false, generation: 1)
    }

    private func plugBack(_ rig: Rig, generation: UInt64 = 2) {
        let listed = DSPiDevice(serial: Self.serial, locationID: 1)
        rig.usb.availableDevices = [listed]
        rig.usb.selectedDevice = listed
        rig.hub.usbConnectionChanged(connected: true, generation: generation)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: .usb) })
    }

    /// A person picks the unit; the hub reaches it over the first link that answers.
    private func pick(_ rig: Rig, expecting link: LinkDeviceLink) {
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: link) })
    }

    private func discovered(_ rig: Rig) {
        rig.wifiLinks.update(discovered: [
            WiFiDiscoveredDevice(id: "sn:\(Self.serial)", serial: Self.serial, mac: nil, host: "127.0.0.1",
                                 port: WiFiTuning.defaultPort, name: "Living Room", platform: 1, firmware: nil,
                                 vendorMajor: 1, wireVersion: 1, tokenProvisioned: true, bonjourInstance: nil,
                                 sources: [.discover], lastSeen: Date(),
                                 control: WiFiControlAdvert(openMode: false, holder: nil)),
        ])
    }

    // MARK: Token

    func testANewTokenReplacesTheBluetoothPathEvenWhileItIsLive() {
        let (ble, _, made) = knownBLE()
        XCTAssertTrue(spin { ble.path(forSerial: Self.serial) != nil })
        let old = ble.path(forSerial: Self.serial) as? FakeWiFiPath
        old?.livenessSubject.send(.online)
        let before = made.all.count
        NotificationCenter.default.post(name: .wifiTokenChanged, object: Self.serial)
        XCTAssertEqual(made.all.count, before + 1)
        XCTAssertFalse(ble.path(forSerial: Self.serial) === old)
        XCTAssertEqual(old?.stops, 1)
    }

    // MARK: Order

    func testLinkOrderIsWiFiThenBluetooth() {
        typealias S = WirelessLinkOrder.Situation
        XCTAssertEqual(WirelessLinkOrder.order(S(wifi: true, wifiAnswering: true, ble: true)), [.wifi, .ble])
        XCTAssertEqual(WirelessLinkOrder.order(S(wifi: true, wifiAnswering: false, ble: true)), [.ble, .wifi])
        XCTAssertEqual(WirelessLinkOrder.order(S(wifi: true, wifiAnswering: false, ble: false)), [.wifi])
        XCTAssertEqual(WirelessLinkOrder.order(S(wifi: false, wifiAnswering: false, ble: true)), [.ble])
        XCTAssertEqual(WirelessLinkOrder.order(S(wifi: false, wifiAnswering: false, ble: false)), [])
    }

    // MARK: No radio, no permission

    func testWithNoBluetoothRadioAPickGoesOverWiFiAsBefore() {
        let rig = makeRig(attachUSB: false)
        let (ble, central, made) = knownBLE(state: .unsupported)
        rig.hub.bleLinks = ble
        pick(rig, expecting: .wifi)
        XCTAssertTrue(ble.reachable.isEmpty)
        XCTAssertEqual(central.connects, 0)
        XCTAssertFalse(made.all.contains { $0.contacted })
    }

    func testWithBluetoothPermissionDeniedAPickGoesOverWiFiAsBefore() {
        let rig = makeRig(attachUSB: false)
        let (ble, _, made) = knownBLE(state: .unauthorized)
        rig.hub.bleLinks = ble
        pick(rig, expecting: .wifi)
        XCTAssertEqual(ble.radioState, .unauthorized)
        XCTAssertFalse(rig.hub.wifiReachable.contains { $0.link == .ble })
        XCTAssertFalse(made.all.contains { $0.contacted })
    }

    // MARK: USB loss

    func testUSBUnplugDoesNotGoToBluetooth() {
        let rig = makeRig()
        let (ble, _, made) = knownBLE()
        rig.hub.bleLinks = ble
        XCTAssertTrue(spin { rig.hub.wifiReachable.contains { $0.serial == Self.serial && $0.link == .ble } })

        unplug(rig)
        XCTAssertFalse(rig.hub.isDeviceAttached)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(rig.hub.isDeviceAttached)
        XCTAssertFalse(made.all.contains { $0.contacted })
        XCTAssertFalse(rig.wifi?.contacted ?? true)
    }

    /// Still powered and seen advertising, the unit returns over Bluetooth as an arrival.
    func testABluetoothSightingAfterAUSBUnplugReconnects() {
        let rig = makeRig()
        let handle = rig.hub.currentHandle
        let (ble, central, made) = knownBLE()
        rig.hub.bleLinks = ble
        unplug(rig)
        central.sight(peripheral)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: .ble) })
        XCTAssertEqual(rig.hub.currentHandle, handle, "back inside the grace")
        XCTAssertEqual(made.all.first?.wantsNotifications, true)
        XCTAssertFalse(rig.wifi?.contacted ?? true, "Wi-Fi was quiet, so Bluetooth went first")
        XCTAssertEqual(rig.transport.currentLink, .ble)
    }

    // MARK: Handover

    func testBluetoothDropMidSessionFallsBackToWiFi() {
        let rig = makeRig(attachUSB: false)
        let (ble, _, made) = knownBLE()
        rig.hub.bleLinks = ble
        XCTAssertTrue(spin { !rig.hub.wifiReachable.isEmpty })
        pick(rig, expecting: .ble)
        let handle = rig.hub.currentHandle
        let blePath = made.all[0]

        blePath.livenessSubject.send(.offline)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .wifi })
        XCTAssertEqual(rig.hub.currentHandle, handle, "the same device, not a detach")
        XCTAssertTrue(rig.hub.isDeviceAttached)
        XCTAssertGreaterThan(blePath.releases, 0, "the Bluetooth path is let go")
        XCTAssertEqual(rig.wifi?.wantsNotifications, true)
    }

    func testWiFiDropHandsOverToBluetooth() {
        let rig = makeRig(attachUSB: false)
        pick(rig, expecting: .wifi)
        let handle = rig.hub.currentHandle
        let (ble, _, made) = knownBLE()
        rig.hub.bleLinks = ble
        XCTAssertTrue(spin { ble.reachable.contains { $0.serial == Self.serial } })

        rig.wifi?.livenessSubject.send(.offline)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .ble })
        XCTAssertEqual(rig.hub.currentHandle, handle)
        XCTAssertEqual(made.all.first?.wantsNotifications, true)
    }

    func testUSBReturningWhileOnBluetoothSwitchesBackAndDisconnects() {
        let rig = makeRig(attachUSB: false)
        let (ble, _, made) = knownBLE()
        rig.hub.bleLinks = ble
        XCTAssertTrue(spin { !rig.hub.wifiReachable.isEmpty })
        pick(rig, expecting: .ble)
        let handle = rig.hub.currentHandle
        let blePath = made.all[0]

        plugBack(rig)
        XCTAssertEqual(rig.hub.currentHandle, handle)
        XCTAssertFalse(blePath.wantsNotifications)
        XCTAssertGreaterThan(blePath.releases, 0, "BYE and disconnect")
    }

    func testWiFiAnsweringMovesOffBluetoothAfterWiFiHasControl() {
        let rig = makeRig(attachUSB: false)
        let (ble, _, made) = knownBLE()
        rig.hub.bleLinks = ble
        XCTAssertTrue(spin { !rig.hub.wifiReachable.isEmpty })
        pick(rig, expecting: .ble)
        let handle = rig.hub.currentHandle
        let blePath = made.all[0]
        let wifi = rig.wifi!
        // Make before break: Bluetooth must still be held while Wi-Fi says HELLO.
        var bleReleasedBeforeWiFi = false
        let watch = wifi.livenessSubject.sink { l in if l == .online, blePath.releases > 0 { bleReleasedBeforeWiFi = true } }

        discovered(rig)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .wifi })
        XCTAssertEqual(rig.hub.currentHandle, handle)
        XCTAssertFalse(bleReleasedBeforeWiFi)
        XCTAssertGreaterThan(blePath.releases, 0)
        XCTAssertFalse(blePath.wantsNotifications)
        XCTAssertEqual(wifi.wantsNotifications, true)
        withExtendedLifetime(watch) {}
    }

    func testTheDeviceListShowsABluetoothOnlyUnitAsBluetooth() {
        let rig = makeRig(attachUSB: false)
        rig.hub.wifiLinks = nil
        let (ble, _, _) = knownBLE()
        rig.hub.bleLinks = ble
        XCTAssertTrue(spin { rig.transport.availableDevices.contains { $0.serial == Self.serial } })
        let entry = rig.transport.availableDevices.first { $0.serial == Self.serial }
        XCTAssertEqual(entry?.link, .ble)
        XCTAssertEqual(entry?.routeLabel, "via Bluetooth")
    }

    // MARK: Identity

    func testAnUnknownAdvertiserIsIdentifiedOnceAndRemembered() {
        var asked: [UUID] = []
        let (c, central, made, records) = makeBLE(identify: { id, done in
            asked.append(id)
            done(.init(serial: Self.serial, name: "Studio", openMode: false))
        })
        c.activate()
        central.sight(peripheral)
        XCTAssertTrue(spin { records.record(forSerial: Self.serial)?.peripheralID == peripheral })
        XCTAssertEqual(records.record(forSerial: Self.serial)?.name, "Studio")
        XCTAssertEqual(records.record(forSerial: Self.serial)?.controlOn, true)
        XCTAssertTrue(spin { c.path(forSerial: Self.serial) != nil })

        central.sight(peripheral)
        central.sight(peripheral)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(asked, [peripheral], "DISCOVER once per unknown advertiser")
        XCTAssertEqual(made.all.count, 1)
        XCTAssertEqual(c.reachable.first?.link, .ble)
        XCTAssertFalse(made.all[0].contacted, "identified, not controlled")
    }

    func testAUnitThisMacHasNoTokenForIsNotControlled() {
        let (c, central, made, records) = makeBLE(hasToken: false, identify: { _, done in
            done(.init(serial: Self.serial, name: nil, openMode: false))
        })
        c.activate()
        central.sight(peripheral)
        XCTAssertTrue(spin { records.record(forSerial: Self.serial) != nil })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(c.path(forSerial: Self.serial))
        XCTAssertTrue(made.all.isEmpty)
        XCTAssertTrue(c.reachable.isEmpty)
    }

    func testAnOpenUnitIsOfferedButNeverAutoConnected() {
        let rig = makeRig(attachUSB: false)
        rig.hub.wifiLinks = nil
        let (c, central, made, _) = makeBLE(hasToken: false, identify: { _, done in
            done(.init(serial: "FEDCBA9876543210", name: "Kitchen", openMode: true))
        })
        rig.hub.bleLinks = c
        c.activate()
        central.sight(peripheral)
        XCTAssertTrue(spin { rig.hub.wifiReachable.contains { $0.serial == "FEDCBA9876543210" && $0.openMode } })
        central.sight(peripheral)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(rig.hub.isDeviceAttached)
        XCTAssertFalse(made.all.contains { $0.contacted })
    }

    func testAnIdentifierMovedToAnotherUnitLeavesTheFirst() {
        let records = BLEDeviceRecords(defaults: defaults())
        records.update(serial: "AAAAAAAAAAAAAAAA") { $0.peripheralID = peripheral; $0.controlOn = true }
        records.update(serial: "BBBBBBBBBBBBBBBB") { $0.peripheralID = peripheral; $0.controlOn = true }
        XCTAssertNil(records.record(forSerial: "AAAAAAAAAAAAAAAA")?.peripheralID)
        XCTAssertEqual(records.record(forPeripheral: peripheral)?.serial, "BBBBBBBBBBBBBBBB")
        XCTAssertTrue(records.anyControlOn)
    }

    func testDiscoverPayloadGivesSerialNameAndOpenMode() {
        var p = [UInt8](repeating: 0, count: 97)
        p[0] = WiFiWire.version
        p.replaceSubrange(16..<22, with: Array("Studio".utf8))
        p.replaceSubrange(48..<64, with: Array(Self.serial.utf8))
        p[64] = 0x01
        let id = BLEDeviceLinks.parseDiscover(p)
        XCTAssertEqual(id, .init(serial: Self.serial, name: "Studio", openMode: true))
        p[0] = 9
        XCTAssertNil(BLEDeviceLinks.parseDiscover(p), "another framing version")
    }

    func testNothingStartsBluetoothUntilAUnitHasItOn() {
        var made = 0
        let c = BLELinkCoordinator(records: BLEDeviceRecords(defaults: defaults()), hasToken: { _ in true },
                                   token: { _ in Self.token }, makeCentral: { made += 1; return FakeBLECentral() },
                                   makePath: { s, _, _ in FakeWiFiPath(serial: s, link: .ble) })
        c.recordsChanged()
        XCTAssertEqual(made, 0, "no central, so macOS never asks for permission")
        XCTAssertEqual(c.radioState, .unknown)
    }
}
