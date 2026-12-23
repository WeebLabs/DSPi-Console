//
//  WiFiTransportTests.swift
//  DSPi ConsoleTests
//
//  The UDP control engine, WiFiDeviceLink and WiFiDeviceTransport against an
//  in-process fake device on 127.0.0.1 (WiFiFakeDevice).
//

import XCTest
import Combine
@testable import DSPi_Console

final class WiFiTransportTests: XCTestCase {
    private var fakes: [WiFiFakeDevice] = []
    private var links: [WiFiDeviceLink] = []
    private var cancellables = Set<AnyCancellable>()

    private static let serial = "0123456789ABCDEF"
    private static let bulkSize = Int(BULK_PARAMS_SIZE)
    private static let bulkChunks = (bulkSize + 511) / 512

    private func fast(resend: TimeInterval = 0.05) -> UDPControlTuning {
        var t = UDPControlTuning()
        t.resendSchedule = Array(repeating: resend, count: 4)
        t.helloInterval = 60
        t.livenessCheckInterval = 0.05
        t.busyRetryDelay = 0.01
        return t
    }

    private func makeFake(token: Data) throws -> WiFiFakeDevice {
        let f = try WiFiFakeDevice(token: token)
        fakes.append(f)
        return f
    }

    private func makeLink(_ fake: WiFiFakeDevice, token: Data, serial: String = WiFiTransportTests.serial,
                          tuning: UDPControlTuning? = nil) -> WiFiDeviceLink {
        let l = WiFiDeviceLink(serial: serial, host: "127.0.0.1", port: fake.port, token: token,
                               tuning: tuning ?? fast())
        links.append(l)
        return l
    }

    private func setup(tuning: UDPControlTuning? = nil) throws -> (WiFiFakeDevice, WiFiDeviceLink) {
        let token = WiFiFakeDevice.randomToken()
        let fake = try makeFake(token: token)
        return (fake, makeLink(fake, token: token, tuning: tuning))
    }

    override func tearDown() {
        cancellables.removeAll()
        links.forEach { $0.stop() }
        links.removeAll()
        fakes.forEach { $0.stop() }
        fakes.removeAll()
        super.tearDown()
    }

    private func get(_ cmd: VendorCommand, value: UInt16 = 0, length: Int) -> LinkCmdRequest {
        LinkCmdRequest(tag: 7, handle: 0, direction: .get, bRequest: cmd.number, wValue: value,
                       wIndex: cmd.usbIndex, wLength: UInt16(length))
    }

    private func set(_ cmd: VendorCommand, value: UInt16 = 0, _ payload: Data) -> LinkCmdRequest {
        LinkCmdRequest(tag: 9, handle: 0, direction: .set, bRequest: cmd.number, wValue: value,
                       wIndex: cmd.usbIndex, payload: payload)
    }

    private func waitUntil(_ timeout: TimeInterval = 2, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return cond()
    }

    // MARK: Resends and dedupe

    func testLostRequestIsResentOnTheSameSeqWithIdenticalBytes() throws {
        let (fake, link) = try setup()
        fake.dropNextRequests(1)
        let r = link.execute(get(VC.SYS.PROTOCOL_INFO, length: 16))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(r.tag, 7)
        XCTAssertEqual(link.engine.datagramsSent, 2)
        let rx = fake.received
        XCTAssertEqual(rx.count, 1)
        XCTAssertEqual(fake.executions(seq: rx[0].request.seq), 1)
        XCTAssertEqual(rx[0].request.wIndex, 0x0100, "the UDP wIndex carries the page only")
    }

    func testLostSetReplyIsAnsweredByDedupeWithoutRerunning() throws {
        let (fake, link) = try setup()
        fake.dropReply { $0.request.type == .set }
        let r = link.execute(set(VC.ROUTE.MASTER_VOLUME, Data([0, 0, 0, 0])))
        XCTAssertEqual(r.status, .ok)
        let rx = fake.received
        XCTAssertEqual(rx.count, 2)
        XCTAssertEqual(rx[0].request.seq, rx[1].request.seq)
        XCTAssertEqual(rx[0].raw, rx[1].raw)
        XCTAssertEqual(fake.executions(seq: rx[0].request.seq), 1)
    }

    func testTransientSetStatusIsNotSavedForDedupe() throws {
        let (fake, link) = try setup()
        fake.forceStatus(0x17) { $0.request.type == .set }
        fake.dropReply { $0.request.type == .set }
        // The busy answer is lost; its resend is run again rather than answered busy from the slot.
        let r = link.execute(set(VC.ROUTE.MASTER_VOLUME, Data([0, 0, 0, 0])))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(fake.executions(seq: fake.received[0].request.seq), 2)
    }

    func testLostGetReplyReruns() throws {
        let (fake, link) = try setup()
        fake.dropReply { $0.request.type == .get }
        let r = link.execute(get(VC.SYS.SERIAL, length: 16))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(r.payload, Data(Self.serial.utf8))
        let seq = fake.received[0].request.seq
        XCTAssertEqual(fake.executions(seq: seq), 2)
    }

    func testTimeoutAfterFourSends() throws {
        let (fake, link) = try setup()
        fake.silent = true
        let r = link.execute(get(VC.SYS.PROTOCOL_INFO, length: 16))
        XCTAssertEqual(r.status, .timeout)
        XCTAssertEqual(link.engine.datagramsSent, WiFiTuning.resendSchedule.count)
    }

    func testOneRequestInFlight() throws {
        let (fake, link) = try setup(tuning: fast(resend: 0.2))
        fake.replyDelay = 0.01
        let group = DispatchGroup()
        let statuses = StatusList()
        for _ in 0..<4 {
            DispatchQueue.global().async(group: group) {
                for _ in 0..<5 { statuses.add(link.execute(self.get(VC.SYS.PROTOCOL_INFO, length: 16)).status) }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(statuses.all, Array(repeating: .ok, count: 20))
        XCTAssertEqual(fake.overlapViolations, 0)
        XCTAssertEqual(Set(fake.received.map { $0.request.seq }).count, 20)
        XCTAssertEqual(link.engine.datagramsSent, 20)
    }

    func testStartingSeqIsRandomPerInstance() throws {
        let token = WiFiFakeDevice.randomToken()
        let fake = try makeFake(token: token)
        // Three anonymous sockets: under the one-controller rule the second meets IN_USE.
        fake.holderRules = false
        for _ in 0..<3 {
            XCTAssertEqual(makeLink(fake, token: token).execute(get(VC.SYS.PROTOCOL_INFO, length: 16)).status, .ok)
        }
        let seqs = fake.received.map { $0.request.seq }
        XCTAssertEqual(seqs.count, 3)
        XCTAssertGreaterThan(Set(seqs).count, 1)
    }

    // MARK: Access

    func testAuthGoesOfflineAndStopsSending() throws {
        let fake = try makeFake(token: WiFiFakeDevice.randomToken())
        let link = makeLink(fake, token: WiFiFakeDevice.randomToken())
        let r = link.execute(get(VC.SYS.PROTOCOL_INFO, length: 16))
        XCTAssertEqual(r.status, .noDevice)
        XCTAssertEqual(link.accessProblem, .tokenRejected)
        XCTAssertEqual(link.liveness, .offline)
        XCTAssertEqual(fake.requestCount, 1)
        XCTAssertEqual(link.execute(set(VC.ROUTE.MASTER_VOLUME, Data([0, 0, 0, 0]))).status, .noDevice)
        link.wantsNotifications = true
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(fake.requestCount, 1)
        XCTAssertEqual(link.engine.datagramsSent, 1)

        // A new token clears the refusal.
        let fresh = WiFiFakeDevice.randomToken()
        fake.token = fresh
        link.reset(token: fresh)
        XCTAssertNil(link.accessProblem)
        XCTAssertEqual(link.execute(get(VC.SYS.PROTOCOL_INFO, length: 16)).status, .ok)
    }

    func testDisabledMapsToControlDisabled() throws {
        let (fake, link) = try setup()
        fake.controlEnabled = false
        let r = link.execute(get(VC.SYS.PROTOCOL_INFO, length: 16))
        XCTAssertEqual(r.status, .noDevice)
        XCTAssertEqual(link.accessProblem, .controlDisabled)
        XCTAssertEqual(link.liveness, .offline)
        fake.controlEnabled = true
        XCTAssertEqual(link.execute(get(VC.SYS.PROTOCOL_INFO, length: 16)).status, .ok)
        XCTAssertNil(link.accessProblem)
    }

    func testWiredOnlyAndUsbOnlyCommandsAreRefusedLocally() throws {
        let (fake, link) = try setup()
        XCTAssertEqual(link.execute(set(VC.SYS.ENTER_BOOTLOADER, Data())).status, .vcBlocked)
        XCTAssertEqual(link.execute(get(VC.MEAS.RTA_BANDS_ALL, length: 256)).status, .vcBlocked)
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(link.engine.datagramsSent, 0)
        XCTAssertEqual(fake.requestCount, 0)
    }

    /// Firmware 0ae2558 allows the output pin SETs over Wi-Fi: they reach the device.
    func testOutputPinSetsGoToTheDevice() throws {
        let (fake, link) = try setup()
        XCTAssertEqual(link.execute(set(VC.OUTPUT.PIN, Data([5]))).status, .ok)
        XCTAssertEqual(link.execute(set(VC.OUTPUT.PIN_R, Data([6]))).status, .ok)
        XCTAssertTrue(fake.received.contains { $0.request.type == .set && $0.command == VC.OUTPUT.PIN })
        XCTAssertTrue(fake.received.contains { $0.request.type == .set && $0.command == VC.OUTPUT.PIN_R })
    }

    // MARK: Bulk

    func testBulkGetInChunks() throws {
        let (fake, link) = try setup()
        let blob = WiFiFakeDevice.patternBlob(Self.bulkSize)
        fake.bulkBlob = blob
        let r = link.execute(get(VC.STORE.ALL_PARAMS, length: Self.bulkSize))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(r.payload, blob)
        let chunks = fake.received.filter { $0.command == VC.STORE.ALL_PARAMS_CHUNK }
        XCTAssertEqual(chunks.count, Self.bulkChunks)
        XCTAssertEqual(chunks.map { Int($0.request.wValue) }, (0..<Self.bulkChunks).map { $0 * 512 })
        XCTAssertEqual(chunks.last?.request.wLength, UInt16(Self.bulkSize - (Self.bulkChunks - 1) * 512))
    }

    func testBulkGetRestartsWhenTheFinalReplyIsLost() throws {
        let (fake, link) = try setup()
        let blob = WiFiFakeDevice.patternBlob(Self.bulkSize)
        fake.bulkBlob = blob
        fake.dropReply { $0.command == VC.STORE.ALL_PARAMS_CHUNK && Int($0.request.wValue) == (Self.bulkChunks - 1) * 512 }
        let r = link.execute(get(VC.STORE.ALL_PARAMS, length: Self.bulkSize))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(r.payload, blob)
        let chunks = fake.received.filter { $0.command == VC.STORE.ALL_PARAMS_CHUNK }
        XCTAssertEqual(chunks.count, 2 * Self.bulkChunks + 1)
    }

    func testBulkGetRetriesABusyChunk() throws {
        let (fake, link) = try setup()
        let blob = WiFiFakeDevice.patternBlob(Self.bulkSize)
        fake.bulkBlob = blob
        fake.forceStatus(0x17, count: 3) { $0.command == VC.STORE.ALL_PARAMS_CHUNK && $0.request.wValue == 1024 }
        let r = link.execute(get(VC.STORE.ALL_PARAMS, length: Self.bulkSize))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(r.payload, blob)
    }

    func testBulkSetIsReassembled() throws {
        let (fake, link) = try setup()
        fake.bulkBlob = Data(count: Self.bulkSize)
        let image = WiFiFakeDevice.patternBlob(Self.bulkSize)
        fake.dropReply { $0.command == VC.STORE.ALL_PARAMS_CHUNK && $0.request.wValue == 512 }
        let r = link.execute(set(VC.STORE.ALL_PARAMS, image))
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(fake.committedBulkSet, image)
        let chunks = fake.received.filter { $0.command == VC.STORE.ALL_PARAMS_CHUNK }
        XCTAssertEqual(chunks.count, Self.bulkChunks + 1, "one resend, answered by dedupe")
        XCTAssertEqual(fake.executedSeqs.count, Self.bulkChunks)
    }

    // MARK: Notifications

    private func paramChanged(source: UInt8) -> Data {
        Data([0x02, 0x02, 0x01, 0x00, 0x50, 0x05, 0x00, 0x00, source, 0, 0, 0])
    }

    func testHelloRegistersAndNotificationsArrive() throws {
        let (fake, link) = try setup()
        let got = PacketList()
        link.onNotification = { got.add($0) }
        link.wantsNotifications = true
        XCTAssertTrue(waitUntil { fake.hasPeer })
        XCTAssertTrue(fake.sendNotification(Data([0x01, 0x02, 0, 0])), "v1, not delivered")
        XCTAssertTrue(fake.sendNotification(paramChanged(source: 10)))
        XCTAssertTrue(waitUntil { got.count == 1 })
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(got.all.map { $0.packet }, [paramChanged(source: 10)])
        XCTAssertEqual(got.all.first?.origin, 0)
    }

    func testHelloExpiryAndReRegistration() throws {
        var tuning = fast()
        tuning.helloInterval = 0.6
        let (fake, link) = try setup(tuning: tuning)
        fake.peerExpiry = 0.25
        let got = PacketList()
        link.onNotification = { got.add($0) }
        link.wantsNotifications = true
        XCTAssertTrue(waitUntil { fake.hasPeer })
        XCTAssertTrue(waitUntil { !fake.hasPeer }, "the peer lapses with no traffic")
        XCTAssertFalse(fake.sendNotification(paramChanged(source: 1)))
        XCTAssertTrue(waitUntil { fake.hasPeer }, "the next HELLO registers again")
        XCTAssertTrue(fake.sendNotification(paramChanged(source: 1)))
        XCTAssertTrue(waitUntil { got.count == 1 })

        link.wantsNotifications = false
        let hellos = fake.received.filter { $0.request.type == .hello }.count
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(fake.received.filter { $0.request.type == .hello }.count, hellos)
    }

    func testTransportDeliversNotificationsWithAttribution() throws {
        let (fake, link) = try setup()
        let transport = WiFiDeviceTransport(link: link)
        var seen: [LinkNotification] = []
        let sub = transport.addNotificationObserver { seen.append($0) }
        transport.connect()
        XCTAssertTrue(waitUntil { transport.isConnected })
        XCTAssertEqual(transport.deviceProtocol, .paged(major: VendorProtocolVersion.major, minor: 0))
        XCTAssertEqual(transport.selectedDevice?.serial, Self.serial)
        XCTAssertTrue(waitUntil { fake.hasPeer })
        fake.sendNotification(paramChanged(source: 10))
        fake.sendNotification(paramChanged(source: 1))
        XCTAssertTrue(waitUntil { seen.count == 2 })
        XCTAssertEqual(seen.map { $0.origin }, [transport.session, 0])
        XCTAssertEqual(transport.getControlResult(request: VC.SYS.SERIAL.number, value: 0,
                                                  index: VC.SYS.SERIAL.usbIndex, length: 16),
                       .success(Data(Self.serial.utf8)))
        sub.cancel()
        transport.disconnect()
    }

    // MARK: Liveness and identity

    func testLivenessDegradesGoesOfflineAndRecovers() throws {
        var tuning = fast()
        tuning.degradedAfter = 0.3
        tuning.offlineAfter = 0.6
        tuning.helloInterval = 0.15
        let (fake, link) = try setup(tuning: tuning)
        var states: [WiFiLiveness] = []
        let lock = NSLock()
        link.livenessPublisher.sink { s in lock.lock(); states.append(s); lock.unlock() }.store(in: &cancellables)
        link.start()
        XCTAssertEqual(link.execute(get(VC.SYS.PROTOCOL_INFO, length: 16)).status, .ok)
        XCTAssertEqual(link.liveness, .online)
        fake.silent = true
        XCTAssertTrue(waitUntil(2) { link.liveness == .offline })
        fake.silent = false
        XCTAssertTrue(waitUntil(2) { link.liveness == .online }, "the keepalive GET is answered")
        lock.lock(); let seen = states; lock.unlock()
        let tail = Array(seen.drop { $0 != .online })
        XCTAssertEqual(Array(tail.prefix(4)), [.online, .degraded, .offline, .online])
    }

    func testIdentifyReadsInfo() throws {
        let (_, link) = try setup()
        guard case .success(let info) = link.readIdentity() else { return XCTFail("identify failed") }
        XCTAssertEqual(info.serial, Self.serial)
        XCTAssertEqual(info.link, .wifi)
        XCTAssertEqual(info.platform, 1)
        XCTAssertEqual(info.firmware, "1.1.7")
        XCTAssertEqual(info.firmwareBeta, 0)
        XCTAssertEqual(info.boardName, "Fake DSPi")
        XCTAssertTrue(link.isConnected)
    }

    func testIdentifyFailsOnSerialMismatch() throws {
        let token = WiFiFakeDevice.randomToken()
        let fake = try makeFake(token: token)
        let link = makeLink(fake, token: token, serial: "FEDCBA9876543210")
        let done = expectation(description: "identify")
        link.identify { result in
            XCTAssertEqual(result.failureValue, .serialMismatch)
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
        XCTAssertFalse(link.isIdentified)
        XCTAssertFalse(link.isConnected)
    }

    func testProbe() throws {
        let (fake, link) = try setup()
        let ok = expectation(description: "answered")
        link.probe(timeout: 1) { XCTAssertTrue($0); ok.fulfill() }
        wait(for: [ok], timeout: 2)
        fake.silent = true
        let no = expectation(description: "silent")
        link.probe(timeout: 0.1) { XCTAssertFalse($0); no.fulfill() }
        wait(for: [no], timeout: 2)
    }
}

private extension Result {
    var failureValue: Failure? { if case .failure(let e) = self { return e }; return nil }
}

private final class StatusList {
    private var items: [LinkStatus] = []
    private let lock = NSLock()
    func add(_ s: LinkStatus) { lock.lock(); items.append(s); lock.unlock() }
    var all: [LinkStatus] { lock.lock(); defer { lock.unlock() }; return items }
}

private final class PacketList {
    private var items: [LinkNotification] = []
    private let lock = NSLock()
    func add(_ n: LinkNotification) { lock.lock(); items.append(n); lock.unlock() }
    var all: [LinkNotification] { lock.lock(); defer { lock.unlock() }; return items }
    var count: Int { all.count }
}
