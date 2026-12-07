//
//  WiFiControlHolderTests.swift
//  DSPi ConsoleTests
//
//  One network controller at a time (firmware current_architecture.md "One
//  network controller"): the wire additions, the engine against WiFiFakeDevice
//  on 127.0.0.1, and the hub's no-ping-pong rules against FakeWiFiPath.
//

import XCTest
import Combine
@testable import DSPi_Console

// MARK: - Wire

final class WiFiControlWireTests: XCTestCase {
    /// A DISCOVER reply of `size` payload bytes with the given tail.
    private func discover(size: Int, byte7: UInt8 = 3, holderFlags: UInt8 = 0,
                          id: [UInt8] = Array(repeating: 0, count: 8), name: String = "") -> Data {
        var p = [UInt8](repeating: 0, count: size)
        p[0] = 1; p[1] = 1; p[2] = 1; p[3] = 1; p[4] = 7; p[6] = 1; p[7] = byte7
        p[14] = 0xC3; p[15] = 0xAA
        for (i, b) in "Living Room".utf8.enumerated() { p[16 + i] = b }
        for (i, b) in "0123456789ABCDEF".utf8.enumerated() { p[48 + i] = b }
        if size > 64 { p[64] = holderFlags }
        if size >= 97 {
            for i in 0..<8 { p[65 + i] = id[i] }
            for (i, b) in name.utf8.prefix(24).enumerated() { p[73 + i] = b }
        }
        return WiFiWire.Reply(type: .discover, seq: 1, status: 0, payload: Data(p)).encode()
    }

    func testSixtyFourByteReplyHasNoControlState() throws {
        let a = try XCTUnwrap(WiFiWire.parseDiscoverReply(discover(size: 64, byte7: 1), host: "192.0.2.4"))
        XCTAssertEqual(a.serial, "0123456789ABCDEF")
        XCTAssertNil(a.control, "byte 7 alone never says open mode")
    }

    func testOpenModeReadFromOffset64WhateverByte7Says() throws {
        // Firmware today keeps "token required" (byte 7 bit 0) set in open mode; later builds clear it.
        for byte7: UInt8 in [3, 2, 1, 0] {
            let a = try XCTUnwrap(WiFiWire.parseDiscoverReply(discover(size: 97, byte7: byte7, holderFlags: 1), host: "h"))
            XCTAssertEqual(a.control?.openMode, true, "byte 7 = \(byte7)")
            XCTAssertNil(a.control?.holder)
            let closed = try XCTUnwrap(WiFiWire.parseDiscoverReply(discover(size: 97, byte7: byte7), host: "h"))
            XCTAssertEqual(closed.control?.openMode, false)
        }
        let short = try XCTUnwrap(WiFiWire.parseDiscoverReply(discover(size: 65, holderFlags: 1), host: "h"))
        XCTAssertEqual(short.control, WiFiControlAdvert(openMode: true, holder: nil))
    }

    func testHolderNamedAndAnonymous() throws {
        let id: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let a = try XCTUnwrap(WiFiWire.parseDiscoverReply(discover(size: 97, holderFlags: 2, id: id, name: "Studio Mac"), host: "h"))
        XCTAssertEqual(a.control?.holder, WiFiHolder(clientID: Data(id), name: "Studio Mac"))
        let anon = try XCTUnwrap(WiFiWire.parseDiscoverReply(discover(size: 97, holderFlags: 2), host: "h"))
        XCTAssertEqual(anon.control?.holder?.isAnonymous, true)
        XCTAssertEqual(WiFiAccessProblem.inUse(holder: anon.control?.holder?.name).userMessage,
                       "This DSPi is in use by another controller.")
    }

    func testHelloPayloadLayout() {
        let id = Data([9, 8, 7, 6, 5, 4, 3, 2])
        let p = WiFiWire.helloPayload(clientID: id, name: "Mac", take: true)
        XCTAssertEqual(p.count, 33)
        XCTAssertEqual(p.prefix(8), id)
        XCTAssertEqual(Array(p[8..<11]), Array("Mac".utf8))
        XCTAssertTrue(p[11..<32].allSatisfy { $0 == 0 })
        XCTAssertEqual(p[32], 1)
        XCTAssertEqual(WiFiWire.helloPayload(clientID: id, name: "Mac", take: false)[32], 0)
    }

    func testNameTruncatesOnACharacterBoundary() {
        // 22 ASCII bytes then a 4-byte emoji: the emoji does not fit in 24.
        let name = String(repeating: "a", count: 22) + "🎛️x"
        let cut = WiFiWire.truncatedName(name, maxBytes: 24)
        XCTAssertEqual(cut, String(repeating: "a", count: 22))
        XCTAssertLessThanOrEqual(cut.utf8.count, 24)
        XCTAssertEqual(WiFiWire.truncatedName("Café Mac mini", maxBytes: 4), "Caf")
    }

    func testHolderNameDropsControlCharacters() {
        XCTAssertEqual(WiFiWire.holderName(Array("Stu\u{7}dio\n".utf8) + [0, 65]), "Studio")
        XCTAssertEqual(WiFiWire.holderName([0, 66]), "")
    }

    func testControlTakenNoticeDecodes() {
        var d = Data([0xA5, 0x41, 0, 0, 24, 0])
        var name = Data("Studio Mac".utf8); name.append(Data(count: 24 - name.count))
        d.append(name)
        XCTAssertEqual(WiFiWire.decode(d), .controlTaken("Studio Mac"))
    }

    func testStrings() {
        XCTAssertEqual(WiFiAccessProblem.inUse(holder: "Studio Mac").userMessage, "This DSPi is in use by Studio Mac.")
        XCTAssertEqual(WiFiAccessProblem.controlTaken(by: "Studio Mac").userMessage,
                       "Disconnected because Studio Mac took control of this DSPi.")
        XCTAssertEqual(WiFiAccessProblem.controlTaken(by: "").userMessage,
                       "Disconnected because another controller took control of this DSPi.")
        XCTAssertEqual(WiFiAccessProblem.inUseText(nil), "In use by another controller")
        XCTAssertTrue(WiFiAccessProblem.controlTaken(by: nil).isTerminal)
        XCTAssertFalse(WiFiAccessProblem.controlDisabled.isTerminal)
    }

    func testClientIDIsMadeOnceAndKept() {
        let suite = "wifi-client-id-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let a = WiFiClientIdentity.storedID(defaults: d)
        XCTAssertEqual(a.count, 8)
        XCTAssertTrue(a.contains { $0 != 0 })
        XCTAssertEqual(WiFiClientIdentity.storedID(defaults: d), a)
        XCTAssertLessThanOrEqual(WiFiClientIdentity.macName().utf8.count, 24)
    }
}

// MARK: - Engine against the fake device

final class WiFiControlEngineTests: XCTestCase {
    private var fakes: [WiFiFakeDevice] = []
    private var links: [WiFiDeviceLink] = []
    private static let serial = "0123456789ABCDEF"

    override func tearDown() {
        links.forEach { $0.stop() }
        links.removeAll()
        fakes.forEach { $0.stop() }
        fakes.removeAll()
        super.tearDown()
    }

    private func tuning() -> UDPControlTuning {
        var t = UDPControlTuning()
        t.resendSchedule = Array(repeating: 0.05, count: 4)
        t.helloInterval = 60
        t.livenessCheckInterval = 0.05
        t.busyRetryDelay = 0.01
        return t
    }

    private func identity(_ name: String, id: UInt8) -> WiFiClientIdentity {
        WiFiClientIdentity(clientID: Data([id, 1, 2, 3, 4, 5, 6, 7]), name: name)
    }

    private func fake(token: Data = Data(repeating: 0x5A, count: 8)) throws -> WiFiFakeDevice {
        let f = try WiFiFakeDevice(token: token)
        fakes.append(f)
        return f
    }

    private func link(_ f: WiFiFakeDevice, _ who: WiFiClientIdentity, token: Data? = nil,
                      tuning t: UDPControlTuning? = nil) -> WiFiDeviceLink {
        let l = WiFiDeviceLink(serial: Self.serial, host: "127.0.0.1", port: f.port,
                               token: token ?? f.token, identity: who, tuning: t ?? tuning())
        links.append(l)
        return l
    }

    private func get(_ l: WiFiDeviceLink, _ cmd: VendorCommand = VC.SYS.PLATFORM, length: Int = 7) -> LinkStatus {
        l.execute(LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: cmd.number,
                                 wIndex: cmd.usbIndex, wLength: UInt16(length))).status
    }

    private func requests(from l: WiFiDeviceLink, _ f: WiFiFakeDevice) -> Int { f.received.count }

    private func waitUntil(_ timeout: TimeInterval = 2, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return cond()
    }

    func testFirstRequestIsPrecededByHelloWithIdentity() throws {
        let f = try fake()
        let a = link(f, identity("Studio Mac", id: 1))
        XCTAssertEqual(get(a), .ok)
        XCTAssertEqual(f.received.first?.request.type, .hello)
        XCTAssertEqual(f.received.first?.request.payload.count, 33)
        XCTAssertEqual(f.holderName, "Studio Mac")
        XCTAssertTrue(a.engine.holdsControl)
    }

    func testSecondControllerIsRefusedWithTheHoldersNameAndThenSendsNothing() throws {
        let f = try fake()
        let a = link(f, identity("Studio Mac", id: 1))
        XCTAssertEqual(get(a), .ok)
        let b = link(f, identity("Kitchen Mac", id: 2))
        XCTAssertEqual(get(b), .noDevice)
        XCTAssertEqual(b.accessProblem, .inUse(holder: "Studio Mac"))
        XCTAssertEqual(b.liveness, .offline)
        let seen = f.received.count
        XCTAssertEqual(get(b), .noDevice)
        b.wantsNotifications = true
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(f.received.count, seen, "a refused client sends nothing more")
        XCTAssertEqual(f.holderName, "Studio Mac")
        XCTAssertEqual(f.takeovers, 0)
    }

    func testTakeControlDisplacesAndTheNoticeEndsTheOldHolder() throws {
        let f = try fake()
        let a = link(f, identity("Studio Mac", id: 1))
        XCTAssertEqual(get(a), .ok)
        let b = link(f, identity("Kitchen Mac", id: 2))
        b.takeControl()
        XCTAssertEqual(get(b), .ok)
        XCTAssertEqual(f.holderName, "Kitchen Mac")
        XCTAssertTrue(waitUntil { a.accessProblem == .controlTaken(by: "Kitchen Mac") })
        XCTAssertEqual(a.liveness, .offline)
        let seen = f.received.count
        XCTAssertEqual(get(a), .noDevice)
        XCTAssertEqual(f.received.count, seen, "the displaced client does not fight back")
    }

    func testLostNoticeIsCaughtByTheNextInUseReply() throws {
        let f = try fake()
        f.dropNotices = true
        let a = link(f, identity("Studio Mac", id: 1))
        XCTAssertEqual(get(a), .ok)
        let b = link(f, identity("Kitchen Mac", id: 2))
        b.takeControl()
        XCTAssertEqual(get(b), .ok)
        XCTAssertNil(a.accessProblem)
        XCTAssertEqual(get(a), .noDevice)
        XCTAssertEqual(a.accessProblem, .controlTaken(by: nil), "a GET's IN_USE carries no name")
        XCTAssertEqual(f.holderName, "Kitchen Mac", "the old holder did not take it back")
    }

    func testTwoTakeoversInQuickSuccession() throws {
        let f = try fake()
        let a = link(f, identity("A", id: 1)), b = link(f, identity("B", id: 2)), c = link(f, identity("C", id: 3))
        XCTAssertEqual(get(a), .ok)
        b.takeControl(); XCTAssertEqual(get(b), .ok)
        c.takeControl(); XCTAssertEqual(get(c), .ok)
        XCTAssertTrue(waitUntil { b.accessProblem == .controlTaken(by: "C") })
        XCTAssertTrue(waitUntil { a.accessProblem != nil })
        XCTAssertEqual(f.holderName, "C")
        XCTAssertEqual(get(a), .noDevice)
        XCTAssertEqual(get(b), .noDevice)
        XCTAssertEqual(f.holderName, "C")
        XCTAssertEqual(f.takeovers, 2)
    }

    func testTakeControlWhenTheDeviceBecameFree() throws {
        let f = try fake()
        let b = link(f, identity("Kitchen Mac", id: 2))
        b.takeControl()
        XCTAssertEqual(get(b), .ok)
        XCTAssertEqual(f.takeovers, 0)
        XCTAssertEqual(f.holderName, "Kitchen Mac")
    }

    func testSameInstallReclaimsSilentlyFromANewSocket() throws {
        let f = try fake()
        let me = identity("Studio Mac", id: 1)
        let a = link(f, me)
        XCTAssertEqual(get(a), .ok)
        let oldPort = f.holderPort
        let a2 = link(f, me)   // app restart or a new interface
        XCTAssertEqual(get(a2), .ok)
        XCTAssertNil(a2.accessProblem)
        XCTAssertNotEqual(f.holderPort, oldPort)
        XCTAssertEqual(f.takeovers, 0)
    }

    func testSleepPastTheLapseReclaimsWhenFree() throws {
        let f = try fake()
        f.peerExpiry = 0.3
        var t = tuning(); t.reclaimAfter = 0.2; t.offlineAfter = 30; t.degradedAfter = 30
        let a = link(f, identity("Studio Mac", id: 1), tuning: t)
        XCTAssertEqual(get(a), .ok)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertNil(f.holderName, "lapsed")
        let before = f.received.count
        XCTAssertEqual(get(a), .ok)
        XCTAssertEqual(f.received[before].request.type, .hello, "HELLO first after a silence")
        XCTAssertEqual(f.holderName, "Studio Mac")
        XCTAssertNil(a.accessProblem)
    }

    func testSleepPastTheLapseFindsItHeldAndStaysKicked() throws {
        let f = try fake()
        f.peerExpiry = 0.3
        var t = tuning(); t.reclaimAfter = 0.2; t.offlineAfter = 30; t.degradedAfter = 30
        let a = link(f, identity("Studio Mac", id: 1), tuning: t)
        XCTAssertEqual(get(a), .ok)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let b = link(f, identity("Kitchen Mac", id: 2), tuning: t)
        XCTAssertEqual(get(b), .ok)
        XCTAssertEqual(get(a), .noDevice)
        XCTAssertEqual(a.accessProblem, .controlTaken(by: "Kitchen Mac"))
        XCTAssertEqual(f.holderName, "Kitchen Mac")
    }

    func testDeviceRebootIsReclaimedSilently() throws {
        let f = try fake()
        let a = link(f, identity("Studio Mac", id: 1))
        XCTAssertEqual(get(a), .ok)
        f.reboot()
        XCTAssertEqual(get(a), .ok)
        XCTAssertNil(a.accessProblem)
        XCTAssertNotNil(f.holderPort)
    }

    func testStopSaysByeSoTheNextConsoleNeedsNoPrompt() throws {
        let f = try fake()
        let a = link(f, identity("Studio Mac", id: 1))
        XCTAssertEqual(get(a), .ok)
        a.release(wait: 0.5)
        XCTAssertTrue(waitUntil { f.releases == 1 })
        XCTAssertNil(f.holderName)
        let b = link(f, identity("Kitchen Mac", id: 2))
        XCTAssertEqual(get(b), .ok)
        XCTAssertEqual(f.takeovers, 0)
    }

    func testRefusedClientSaysNoBye() throws {
        let f = try fake()
        let a = link(f, identity("Studio Mac", id: 1))
        XCTAssertEqual(get(a), .ok)
        let b = link(f, identity("Kitchen Mac", id: 2))
        XCTAssertEqual(get(b), .noDevice)
        let seen = f.received.count
        b.release(wait: 0.2)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(f.received.count, seen)
        XCTAssertEqual(f.holderName, "Studio Mac")
    }

    func testKickedDuringABulkReadThenTheTakerReadsFromOffsetZero() throws {
        let f = try fake()
        f.bulkBlob = WiFiFakeDevice.patternBlob(5920)
        f.replyDelay = 0.03
        let a = link(f, identity("Studio Mac", id: 1))
        XCTAssertEqual(get(a), .ok)
        let bulk = LinkCmdRequest(tag: 3, handle: 0, direction: .get, bRequest: VC.STORE.ALL_PARAMS.number,
                                  wIndex: VC.STORE.ALL_PARAMS.usbIndex, wLength: 5920)
        let done = expectation(description: "A's read ends")
        var aStatus: LinkStatus?
        DispatchQueue.global().async { aStatus = a.execute(bulk).status; done.fulfill() }
        XCTAssertTrue(waitUntil { f.received.filter { $0.command == VC.STORE.ALL_PARAMS_CHUNK }.count >= 3 })
        let b = link(f, identity("Kitchen Mac", id: 2))
        b.takeControl()
        f.replyDelay = 0
        let r = b.execute(bulk)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(aStatus, .noDevice)
        XCTAssertEqual(r.status, .ok)
        XCTAssertEqual(r.payload, f.bulkBlob)
        let bChunks = f.received.filter { $0.command == VC.STORE.ALL_PARAMS_CHUNK && $0.fromPort == f.holderPort }
        XCTAssertEqual(bChunks.first?.request.wValue, 0, "the taker starts at offset 0")
    }

    func testFirmwareWithoutTheRuleKeepsWorking() throws {
        let f = try fake()
        f.holderRules = false
        let a = link(f, identity("Studio Mac", id: 1))
        XCTAssertEqual(get(a), .ok)
        XCTAssertEqual(f.received.first?.request.payload.count, 33, "an older device ignores the payload")
        let b = link(f, identity("Kitchen Mac", id: 2))
        XCTAssertEqual(get(b), .ok, "no IN_USE from older firmware")
        a.release(wait: 0.2)
        XCTAssertEqual(get(b), .ok)
        XCTAssertNil(a.accessProblem)
        XCTAssertNil(b.accessProblem)
    }

    func testOpenModeAcceptsNoTokenAndAuthMeansOpenModeOff() throws {
        let f = try fake()
        f.openMode = true
        let zero = Data(count: 8)
        let a = link(f, identity("Studio Mac", id: 1), token: zero)
        XCTAssertEqual(get(a), .ok)
        f.openMode = false
        f.reboot()
        XCTAssertEqual(get(a), .noDevice)
        XCTAssertEqual(a.accessProblem, .openModeOff)
    }
}

// MARK: - Hub

final class WiFiControlHubTests: XCTestCase {
    private static let serial = "0123456789ABCDEF"
    private static let token = Data(repeating: 0x5A, count: 8)
    private static let me = Data([1, 1, 1, 1, 1, 1, 1, 1])
    private var suites: [String] = []

    override func tearDown() {
        for s in suites { UserDefaults().removePersistentDomain(forName: s) }
        suites = []
        super.tearDown()
    }

    private struct Rig {
        let hub: LinkHub
        let usb: USBDevice
        let transport: HubTransport
        let links: WiFiLinkCoordinator
        let board: LinkFakeDevice
        var path: FakeWiFiPath? { links.path(forSerial: WiFiControlHubTests.serial) as? FakeWiFiPath }
    }

    private func makeRig(adopted: Bool = true, attachUSB: Bool = false) -> Rig {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("wifi-holder-\(UUID().uuidString).json"))
        let hub = LinkHub(usb: usb, policy: LinkPolicy.bundled ?? .empty, auth: auth)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        hub.wifiConnectWindow = 0.5
        hub.wifiRetryInterval = 0.05
        let suite = "wifi-holder-\(UUID().uuidString)"
        suites.append(suite)
        let records = WiFiDeviceRecords(defaults: UserDefaults(suiteName: suite)!)
        if adopted {
            records.save(WiFiDeviceRecord(serial: Self.serial, mac: "02:00:00:00:00:01", port: WiFiTuning.defaultPort,
                                          lastHost: "127.0.0.1", adoptedAt: Date()))
        }
        let tokens = adopted ? [Self.serial: Self.token] : [:]
        let links = WiFiLinkCoordinator(records: records, hasToken: { tokens[$0] != nil }, token: { tokens[$0] },
                                        clientID: Self.me,
                                        makePath: { serial, _, _, _ in FakeWiFiPath(serial: serial) })
        links.recordsChanged()
        hub.wifiLinks = links
        let transport = HubTransport(hub: hub, usb: usb)
        let board = LinkFakeDevice(serial: Self.serial)
        hub.usbDeviceFactory = { _ in board }
        let rig = Rig(hub: hub, usb: usb, transport: transport, links: links, board: board)
        if attachUSB { plug(rig, generation: 1) }
        return rig
    }

    private func plug(_ rig: Rig, generation: UInt64) {
        let listed = DSPiDevice(serial: Self.serial, locationID: 1)
        rig.usb.availableDevices = [listed]
        rig.usb.selectedDevice = listed
        rig.hub.usbConnectionChanged(connected: true, generation: generation)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: .usb) })
    }

    private func unplug(_ rig: Rig, generation: UInt64 = 1) {
        rig.usb.availableDevices = []
        rig.usb.selectedDevice = nil
        rig.hub.usbConnectionChanged(connected: false, generation: generation)
    }

    private func sighting(holder: WiFiHolder?, open: Bool = false) -> WiFiDiscoveredDevice {
        WiFiDiscoveredDevice(id: "sn:\(Self.serial)", serial: Self.serial, mac: nil, host: "127.0.0.1",
                             port: WiFiTuning.defaultPort, name: "Living Room", platform: 1, firmware: nil,
                             vendorMajor: 1, wireVersion: 1, tokenProvisioned: true, bonjourInstance: nil,
                             sources: [.discover], lastSeen: Date(),
                             control: WiFiControlAdvert(openMode: open, holder: holder))
    }

    private static let studio = WiFiHolder(clientID: Data([2, 2, 2, 2, 2, 2, 2, 2]), name: "Studio Mac")

    private func spin(_ timeout: TimeInterval = 3, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func settle(_ t: TimeInterval = 0.4) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }

    func testDeviceHeldElsewhereIsListedAsInUseAndNotContacted() throws {
        let rig = makeRig()
        rig.links.update(discovered: [sighting(holder: Self.studio)])
        XCTAssertTrue(spin { rig.transport.availableDevices.first?.inUseBy == Self.studio })
        rig.hub.selectWiFiDevice(serial: Self.serial)
        settle()
        XCTAssertEqual(rig.path?.contacted, false, "a non-holder gets nothing")
        XCTAssertEqual(rig.hub.wifiConflict, WiFiControlConflict(serial: Self.serial, problem: .inUse(holder: "Studio Mac")))
        XCTAssertFalse(rig.hub.isDeviceAttached)
    }

    func testHeldByThisConsoleReadsFree() {
        let rig = makeRig()
        rig.links.update(discovered: [sighting(holder: WiFiHolder(clientID: Self.me, name: "This Mac"))])
        XCTAssertNil(rig.links.holder(forSerial: Self.serial))
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: .wifi) })
    }

    func testTakeControlConnectsAndClearsThePrompt() {
        let rig = makeRig()
        rig.links.update(discovered: [sighting(holder: Self.studio)])
        rig.path?.holder = "Studio Mac"
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertNotNil(rig.hub.wifiConflict)
        rig.hub.takeWiFiControl(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: .wifi) })
        XCTAssertEqual(rig.path?.takes, 1)
        XCTAssertNil(rig.hub.wifiConflict)
        XCTAssertNil(rig.hub.wifiHeldElsewhere[Self.serial])
    }

    func testTakeControlWhenTheDeviceHasMeanwhileBecomeFree() {
        let rig = makeRig()
        rig.links.update(discovered: [sighting(holder: Self.studio)])   // stale: nobody holds it now
        rig.hub.takeWiFiControl(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: Self.serial, link: .wifi) })
        XCTAssertNil(rig.hub.wifiConflict)
    }

    func testKickedIsTerminalNoRetryAndLinkClientsSeeTheReason() throws {
        let rig = makeRig()
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .wifi })
        let remote = rig.hub.openSession(role: .control)
        let events = LinkLockedBox<DeviceRegistryEvent>()
        remote.onDeviceEvent = { events.add($0) }
        let path = try XCTUnwrap(rig.path)
        let probes = path.probes

        path.refuse(.controlTaken(by: "Studio Mac"))
        XCTAssertTrue(spin { !rig.hub.isDeviceAttached })
        XCTAssertEqual(rig.hub.wifiConflict?.problem, .controlTaken(by: "Studio Mac"))
        XCTAssertNotNil(rig.hub.wifiHeldElsewhere[Self.serial])
        XCTAssertNil(rig.hub.wifiRetrySerial, "no retry timer")
        settle(0.5)   // ten retry intervals
        XCTAssertEqual(path.probes, probes, "never reconnects by itself")
        let offline = rig.hub.registry.device(serial: Self.serial)
        XCTAssertEqual(offline?.state, .offline)
        XCTAssertEqual(offline?.offlineReason, LinkOfflineReason(code: LinkOfflineReason.controlTaken, holder: "Studio Mac"))
        XCTAssertTrue(events.all.contains {
            if case .changed(let d) = $0 { return d.offlineReason?.code == LinkOfflineReason.controlTaken }
            return false
        })
    }

    func testFailoverWhileAnotherMacHoldsWiFiShowsInUseAndDoesNotLoop() {
        let rig = makeRig(attachUSB: true)
        rig.links.update(discovered: [sighting(holder: Self.studio)])
        unplug(rig)
        XCTAssertTrue(spin { !rig.hub.isDeviceAttached })
        XCTAssertEqual(rig.hub.wifiConflict?.problem, .inUse(holder: "Studio Mac"))
        settle(0.5)
        XCTAssertEqual(rig.path?.contacted, false)
    }

    func testFailoverMeetingInUseFromTheDeviceTriesOnce() {
        let rig = makeRig(attachUSB: true)   // no DISCOVER view: the device itself says IN_USE
        rig.path?.holder = "Studio Mac"
        unplug(rig)
        XCTAssertTrue(spin { rig.hub.wifiConflict != nil })
        XCTAssertFalse(rig.hub.isDeviceAttached)
        XCTAssertEqual(rig.hub.wifiConflict?.problem, .inUse(holder: "Studio Mac"))
        settle(0.5)
        XCTAssertEqual(rig.path?.probes, 1, "no loop")
        XCTAssertNil(rig.hub.wifiRetrySerial)
    }

    func testRetryAfterASilentDropFindsItTakenAndStops() {
        let rig = makeRig()
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .wifi })
        rig.path?.livenessSubject.send(.offline)   // out of range, no notice
        XCTAssertTrue(spin { !rig.hub.isDeviceAttached })
        rig.links.update(discovered: [sighting(holder: Self.studio)])
        XCTAssertTrue(spin { rig.hub.wifiConflict != nil })
        XCTAssertEqual(rig.hub.wifiConflict?.problem, .controlTaken(by: "Studio Mac"))
        XCTAssertNil(rig.hub.wifiRetrySerial)
    }

    func testUSBClearsTheLedgerAndIsNeverBlocked() {
        let rig = makeRig()
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .wifi })
        rig.path?.refuse(.controlTaken(by: "Studio Mac"))
        XCTAssertTrue(spin { rig.hub.wifiConflict != nil })
        plug(rig, generation: 2)
        XCTAssertNil(rig.hub.wifiConflict)
        XCTAssertNil(rig.hub.wifiHeldElsewhere[Self.serial])
        XCTAssertEqual(rig.hub.attachment?.link, .usb)
    }

    func testRefusalOfANonCurrentPathLeavesTheAttachedDeviceAlone() {
        let rig = makeRig(attachUSB: true)
        let other = FakeWiFiPath(serial: "FEDCBA9876543210")
        other.refuse(.controlTaken(by: "Studio Mac"))
        settle(0.2)
        XCTAssertEqual(rig.hub.attachment, HubAttachment(serial: Self.serial, link: .usb))
        XCTAssertNil(rig.hub.wifiConflict)
    }

    func testPickingUSBReleasesWiFiWithBye() {
        let rig = makeRig()
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .wifi })
        plug(rig, generation: 2)
        XCTAssertEqual(rig.path?.releases, 1, "switching to USB says BYE")
    }

    func testQuitReleasesTheHeldDevice() {
        let rig = makeRig()
        rig.hub.selectWiFiDevice(serial: Self.serial)
        XCTAssertTrue(spin { rig.hub.attachment?.link == .wifi })
        rig.hub.releaseWiFiForQuit(wait: 0)
        XCTAssertEqual(rig.path?.releases, 1)
    }

    func testOpenModeDeviceIsListedWithNoTokenAndClosedOneIsNot() {
        let rig = makeRig(adopted: false)
        rig.links.update(discovered: [sighting(holder: nil, open: false)])
        XCTAssertNil(rig.links.path(forSerial: Self.serial))
        XCTAssertTrue(rig.links.reachable.isEmpty)
        rig.links.update(discovered: [sighting(holder: nil, open: true)])
        XCTAssertNotNil(rig.links.path(forSerial: Self.serial))
        XCTAssertEqual(rig.links.reachable, [WiFiReachableDevice(serial: Self.serial, name: "Living Room", openMode: true)])
        rig.links.update(discovered: [sighting(holder: Self.studio, open: true)])
        XCTAssertEqual(rig.links.reachable.first?.heldBy, Self.studio)
    }

    func testHubRouteIsPreferredWhileWiFiIsInUse() {
        let local = DSPiDevice(serial: Self.serial, locationID: 0, link: .wifi, inUseBy: Self.studio)
        let hubDevice = DSPiDevice(serial: Self.serial, locationID: 0,
                                   hub: RemoteHubRef(hubID: "hub-1", hubName: "Studio Mac", handle: 1),
                                   remoteName: "Living Room")
        let merged = CompositeTransport.mergeRoutes(local: [local], hubs: [], connected: ["hub-1": [hubDevice]],
                                                    pinned: nil)
        XCTAssertEqual(merged.first?.hub?.hubID, "hub-1", "the hub is the default route")
        XCTAssertEqual(merged.first?.routes.count, 2)
        // Free: this Mac's own Wi-Fi keeps its place ahead of the hub.
        var free = local; free.inUseBy = nil
        let mergedFree = CompositeTransport.mergeRoutes(local: [free], hubs: [], connected: ["hub-1": [hubDevice]],
                                                        pinned: nil)
        XCTAssertNil(mergedFree.first?.hub)
    }

    func testLinkClientSeesWhyTheHubLetGo() {
        let d = LinkDeviceInfo(handle: 1, serial: Self.serial, state: .offline,
                               offlineReason: LinkOfflineReason.controlTaken, offlineHolder: "Studio Mac")
        XCTAssertEqual(NetworkTransport.offlineReason(d, hubName: "Kitchen"),
                       "Kitchen was disconnected because Studio Mac took control of this DSPi.")
        let json = try? LinkMessage.deviceChanged(LinkDeviceEvent(device: d)).encoded()
        let text = json.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertTrue(text.contains("\"offline_reason\":\"wifi_control_taken\""))
        let plain = LinkDeviceInfo(handle: 1, serial: Self.serial)
        let plainText = (try? LinkMessage.deviceChanged(LinkDeviceEvent(device: plain)).encoded())
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertFalse(plainText.contains("offline_reason"), "absent unless set")
    }
}
