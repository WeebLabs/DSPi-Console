//
//  WiFiCapabilityTests.swift
//  DSPi ConsoleTests
//
//  What a Wi-Fi link may send and what it reports the board implements:
//  wired-only refusals from the registry flag alone, their wording, the
//  command set read over Wi-Fi, and USB keeping its ordered path.  Fakes only.
//

import XCTest
@testable import DSPi_Console

/// A GET/SET bitmap page as SYS.PAGE_COMMANDS returns it, from the registry.
func registryBitmap(page: UInt8) -> Data {
    var map = [UInt8](repeating: 0, count: 64)
    for info in VendorCommandRegistry.all where info.command.page == page {
        let n = Int(info.command.number)
        if info.hasGet { map[n >> 3] |= 1 << (n & 7) }
        if info.hasSet { map[32 + (n >> 3)] |= 1 << (n & 7) }
    }
    return Data(map)
}

final class WiFiWiredOnlyTests: XCTestCase {
    private static let serial = "0123456789ABCDEF"
    private var fakes: [WiFiFakeDevice] = []
    private var links: [WiFiDeviceLink] = []

    override func tearDown() {
        links.forEach { $0.stop() }
        fakes.forEach { $0.stop() }
        links.removeAll(); fakes.removeAll()
        super.tearDown()
    }

    private func setup() throws -> (WiFiFakeDevice, WiFiDeviceLink) {
        let token = WiFiFakeDevice.randomToken()
        let f = try WiFiFakeDevice(token: token)
        var t = UDPControlTuning()
        t.resendSchedule = [0.05, 0.1, 0.2, 0.4]
        t.helloInterval = 60
        let l = WiFiDeviceLink(serial: Self.serial, host: "127.0.0.1", port: f.port, token: token,
                               identity: nil, tuning: t)
        fakes.append(f); links.append(l)
        return (f, l)
    }

    /// Computed from the flags directly, not through the transport's own helper.
    private static func flaggedWiredOnly(_ info: VendorCommandInfo, set: Bool) -> Bool {
        if info.command == VC.STORE.ALL_PARAMS || info.command == VC.STORE.ALL_PARAMS_CHUNK { return false }
        if info.flags.contains(.usbOnly) { return true }
        return set && (info.flags.contains(.setUsbOnly) || info.flags.contains(.wiredOnly))
    }

    private func request(_ info: VendorCommandInfo, set: Bool) -> LinkCmdRequest {
        LinkCmdRequest(tag: 1, handle: 0, direction: set ? .set : .get, bRequest: info.command.number,
                       wValue: 0, wIndex: info.command.usbIndex, wLength: set ? 0 : 8,
                       payload: set ? Data(count: max(info.setMin, 1)) : Data())
    }

    func testEveryWiredOnlyCommandIsRefusedLocallyWithoutADatagram() throws {
        let (f, l) = try setup()
        _ = l.readIdentity()
        XCTAssertTrue(l.isConnected)
        let before = f.received.count
        var refused = 0
        for info in VendorCommandRegistry.all {
            for set in [false, true] where (set ? info.hasSet : info.hasGet) && Self.flaggedWiredOnly(info, set: set) {
                let r = l.execute(request(info, set: set))
                XCTAssertEqual(r.status, .vcBlocked, "\(info.pageName).\(info.name) \(set ? "SET" : "GET")")
                let p = l.executePoll(request(info, set: set))
                XCTAssertEqual(p.status, .vcBlocked, "poll \(info.pageName).\(info.name)")
                refused += 1
            }
        }
        XCTAssertGreaterThan(refused, 10, "the registry carries wired-only commands")
        XCTAssertEqual(f.received.count, before, "nothing refused reached the device")
    }

    func testPinPickersFollowTheRegistryFlagAlone() {
        let wifi = DeviceLinkStatus()
        wifi.link = .wifi
        let usb = DeviceLinkStatus()
        usb.link = .usb
        for function in PinFunction.allCases {
            guard let cmd = function.pinSetCommand else { continue }
            let info = VendorCommandRegistry.info(for: cmd)!
            XCTAssertEqual(wifi.isAvailable(cmd, set: true), !Self.flaggedWiredOnly(info, set: true), "\(function)")
            XCTAssertTrue(usb.isAvailable(cmd, set: true), "\(function) over USB")
        }
    }

    func testBlockedAndTimeoutReadDifferently() {
        XCTAssertEqual(LegacyStatusFamily.pin.byte(for: .vcBlocked), PIN_CONFIG_WIRED_ONLY)
        XCTAssertNil(LegacyStatusFamily.pin.byte(for: .timeout), "no verdict: callers answer 0xFF")
        XCTAssertNotEqual(PIN_CONFIG_WIRED_ONLY, 0xFF)
        XCTAssertEqual(VendorRefusal(command: VC.OUTPUT.PIN, value: 0, status: .vcBlocked).reason,
                       "available over USB only")
    }

    func testPinApplyNamesARefusalAndASilenceApart() {
        for (status, text) in [(PIN_CONFIG_WIRED_ONLY, "Output 1 GPIO not changed: available over USB only"),
                               (UInt8(0xFF), "Output 1 GPIO not changed: the device did not answer")] {
            let dev = FixedPinDevice(status)
            let r = PinIOApply(device: dev, current: PinIOConfig(outputPins: [6, 7]),
                               target: PinIOConfig(outputPins: [10, 7]))
            r.run()
            XCTAssertEqual(r.problems.first, text)
        }
    }
}

/// Answers every pin op with one status.
private final class FixedPinDevice: PinIODevice {
    let status: UInt8
    init(_ status: UInt8) { self.status = status }
    func perform(_ op: PinIOOp) -> UInt8 { status }
    func waitForApply(_ op: PinIOOp) -> Bool { true }
    func freeMask(outputIndex: Int) -> UInt64? { nil }
    func freeMask(spdifInput: Int) -> UInt64? { nil }
    func freeMask(i2sPair: Int) -> UInt64? { nil }
    func claimedPins() -> Set<UInt8>? { nil }
    func conflictText(_ op: PinIOOp, pins: [UInt8]) -> String? { nil }
}

final class WiFiCommandSetTests: XCTestCase {
    private static let serial = "0123456789ABCDEF"

    /// Settings > Wireless and the Bluetooth input gate on these over Wi-Fi.
    func testDirectWiFiTransportReadsTheCommandSetOnConnect() throws {
        let token = WiFiFakeDevice.randomToken()
        let f = try WiFiFakeDevice(token: token)
        defer { f.stop() }
        f.getHandler = { cmd, value, _ in
            cmd == VC.SYS.PAGE_COMMANDS ? (0, registryBitmap(page: UInt8(value))) : nil
        }
        let link = WiFiDeviceLink(serial: Self.serial, host: "127.0.0.1", port: f.port, token: token, identity: nil)
        let transport = WiFiDeviceTransport(link: link)
        defer { transport.disconnect() }
        transport.connect()
        let end = Date().addingTimeInterval(3)
        while !transport.isConnected && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(transport.isConnected)
        XCTAssertNil(transport.implements(VC.RADIO.STATUS, set: false), "unknown until read")
        transport.prepareCapabilities()
        XCTAssertEqual(transport.implements(VC.RADIO.STATUS, set: false), true)
        XCTAssertEqual(transport.implements(VC.RADIO.WL_SOURCES, set: true), true)
        XCTAssertEqual(transport.implements(VC.SYS.SERIAL, set: true), false)
    }

    /// A poll mark changes nothing on a USB device: it queues behind earlier commands.
    func testUSBRouterKeepsADisposableGetInOrder() {
        let device = LinkFakeDevice()
        let gate = DispatchSemaphore(value: 0)
        device.responder = { req in
            if VendorCommand(req.commandID) == VC.SYS.SERIAL { gate.wait() }
            return LinkCmdResponse(tag: req.tag, status: .ok, payload: Data(count: Int(req.wLength)))
        }
        let router = CommandRouter(handle: 1, device: device, policy: LinkPolicy.bundled!)
        let local = RouterSession(id: 1, role: .admin, exemptFromInflightCap: true)
        let order = LinkLockedBox<String>()
        let done = expectation(description: "both")
        done.expectedFulfillmentCount = 2
        router.submit(LinkCmdRequest(tag: 1, handle: 1, direction: .get, bRequest: VC.SYS.SERIAL.number,
                                     wValue: 0, wIndex: VC.SYS.SERIAL.usbIndex, wLength: 16),
                      session: local) { _ in order.add("serial"); done.fulfill() }
        var poll = LinkCmdRequest(tag: 2, handle: 1, direction: .get, bRequest: VC.MEAS.LEVELS.number,
                                  wValue: 0, wIndex: VC.MEAS.LEVELS.usbIndex, wLength: 16)
        poll.disposable = true
        router.submit(poll, session: local) { _ in order.add("poll"); done.fulfill() }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(order.all, [], "USB has no bypass: the poll waits its turn")
        gate.signal()
        wait(for: [done], timeout: 2)
        XCTAssertEqual(order.all, ["serial", "poll"])
    }
}
