//
//  LastBoardWaitTests.swift
//  DSPi ConsoleTests
//
//  Console waits for its board only after a drop it expects: a restart or
//  bootloader request, a firmware install, a Mac sleep.  An unplug waits for
//  nothing, and another board takes over at once.
//

import XCTest
import Combine
@testable import DSPi_Console

final class LastBoardWaitTests: XCTestCase {
    private static let a = "AAAA0000AAAA0000"
    private static let b = "BBBB0000BBBB0000"

    private func spin(_ timeout: TimeInterval = 3, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private struct Rig {
        let usb: USBDevice
        let hub: LinkHub
        let transport: HubTransport
    }

    /// Board A attached over USB on an inert USBDevice, optionally with B listed beside it.
    private func makeRig(withB: Bool = false) -> Rig {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("last-board-\(UUID().uuidString).json"))
        let hub = LinkHub(usb: usb, policy: LinkPolicy.bundled ?? .empty, auth: auth)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))   // the inert USBDevice's initial false
        let rig = Rig(usb: usb, hub: hub, transport: HubTransport(hub: hub, usb: usb))
        plug(rig, Self.a, generation: 1)
        if withB { _ = usb.boardsMatched([DSPiDevice(serial: Self.b, locationID: 2)]) }
        return rig
    }

    private func plug(_ rig: Rig, _ serial: String, generation: UInt64) {
        let listed = DSPiDevice(serial: serial, locationID: 1)
        if !rig.usb.availableDevices.contains(listed) { rig.usb.availableDevices.append(listed) }
        rig.usb.selectedDevice = listed
        rig.hub.usbDeviceFactory = { _ in LinkFakeDevice(serial: serial) }
        rig.hub.usbConnectionChanged(connected: true, generation: generation)
        XCTAssertTrue(spin { rig.hub.attachment == HubAttachment(serial: serial, link: .usb) })
    }

    /// What USBDevice's termination callback does, then the hub hearing of it.
    private func drop(_ rig: Rig, _ serial: String, generation: UInt64) {
        rig.usb.boardsLeft(terminated: [serial], stillPresent: nil)
        rig.hub.usbConnectionChanged(connected: false, generation: generation)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))   // the `false` boardsLeft published
    }

    /// A restart as any session sends it: SYS.ENTER_BOOTLOADER through the hub.
    private func restart(_ rig: Rig) {
        let cmd = VC.SYS.ENTER_BOOTLOADER
        let req = LinkCmdRequest(tag: 1, handle: rig.hub.currentHandle, direction: .set, bRequest: cmd.number,
                                 wValue: 0, wIndex: cmd.usbIndex, wLength: 0, payload: Data())
        rig.hub.submit(req, from: LinkHub.localSessionID) { _ in }
        _ = spin(0.1) { false }
    }

    // MARK: - An unplug waits for nothing

    func testAnUnplugWithAnotherUSBBoardSwitchesAtOnce() {
        let rig = makeRig(withB: true)
        drop(rig, Self.a, generation: 1)
        XCTAssertNil(rig.hub.awaitedSerial)
        XCTAssertEqual(rig.usb.selectedDevice?.serial, Self.b, "the board still there is taken at once")
    }

    func testAnUnplugWithNothingElseClearsTheSelection() {
        let rig = makeRig()
        drop(rig, Self.a, generation: 1)
        XCTAssertNil(rig.usb.selectedDevice)
        XCTAssertTrue(spin { rig.transport.availableDevices.isEmpty })
    }

    /// Unplug A, plug B into the same cable: B opens as any new board does.
    func testACableSwapOpensTheNewBoard() {
        let rig = makeRig()
        drop(rig, Self.a, generation: 1)
        XCTAssertEqual(rig.usb.boardsMatched([DSPiDevice(serial: Self.b, locationID: 1)])?.serial, Self.b)
    }

    // MARK: - An expected drop waits

    func testARestartWithTwoBoardsStaysOnTheSameBoard() {
        let rig = makeRig(withB: true)
        restart(rig)
        drop(rig, Self.a, generation: 1)
        XCTAssertEqual(rig.hub.awaitedSerial, Self.a)
        _ = spin(0.2) { false }
        XCTAssertEqual(rig.usb.selectedDevice?.serial, Self.a, "no jump to the other board")
        XCTAssertEqual(Set(rig.transport.availableDevices.map(\.serial)), [Self.a, Self.b], "both listed")

        XCTAssertEqual(rig.usb.boardsMatched([DSPiDevice(serial: Self.a, locationID: 1)])?.serial, Self.a,
                       "the returning board reopens")
        plug(rig, Self.a, generation: 2)
        XCTAssertNil(rig.hub.awaitedSerial)
    }

    /// On wake every board re-enumerates, in either order; B must not take over.
    func testAWakeWithTwoBoardsStaysOnTheSameBoard() {
        for bFirst in [true, false] {
            let rig = makeRig(withB: true)
            rig.hub.systemWillSleep()
            if bFirst { rig.usb.boardsLeft(terminated: [Self.b], stillPresent: nil) }
            drop(rig, Self.a, generation: 1)
            if !bFirst { rig.usb.boardsLeft(terminated: [Self.b], stillPresent: nil) }
            _ = spin(0.1) { false }
            rig.hub.systemDidWake()
            XCTAssertEqual(rig.hub.awaitedSerial, Self.a)
            XCTAssertNil(rig.usb.boardsMatched([DSPiDevice(serial: Self.b, locationID: 2)]), "B waits")
            _ = spin(0.1) { false }
            XCTAssertEqual(rig.usb.selectedDevice?.serial, Self.a, bFirst ? "B dropped first" : "A dropped first")
            XCTAssertEqual(rig.usb.boardsMatched([DSPiDevice(serial: Self.a, locationID: 1)])?.serial, Self.a)
        }
    }

    func testABoardDroppedDuringAFirmwareInstallIsWaitedFor() {
        let rig = makeRig(withB: true)
        let installer = ObjectIdentifier(self)
        FirmwareInstallActivity.shared.set(installer, active: true)
        defer { FirmwareInstallActivity.shared.set(installer, active: false) }
        drop(rig, Self.a, generation: 1)
        XCTAssertEqual(rig.hub.awaitedSerial, Self.a)
        XCTAssertEqual(rig.usb.selectedDevice?.serial, Self.a)
    }

    func testTheWaitExpires() {
        let rig = makeRig(withB: true)
        rig.hub.expectedReturnWindow = 0.3
        restart(rig)
        drop(rig, Self.a, generation: 1)
        XCTAssertEqual(rig.hub.awaitedSerial, Self.a)
        XCTAssertTrue(spin { rig.hub.awaitedSerial == nil })
        XCTAssertTrue(spin { rig.usb.selectedDevice?.serial == Self.b }, "ordinary auto-connect resumes")
    }

    func testAPickDuringTheWaitEndsIt() {
        let rig = makeRig(withB: true)
        restart(rig)
        drop(rig, Self.a, generation: 1)
        plug(rig, Self.b, generation: 2)   // what USBDevice.selectDevice(B) leads to
        XCTAssertNil(rig.hub.awaitedSerial)
        _ = spin(0.2) { false }
        XCTAssertEqual(rig.transport.selectedDevice?.serial, Self.b)
    }

    /// A board the hub never attached (legacy firmware) is waited for only after Console restarts it.
    func testALegacyBoardIsNotWaitedForAfterAnUnplug() {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("last-board-\(UUID().uuidString).json"))
        let hub = LinkHub(usb: usb, policy: LinkPolicy.bundled ?? .empty, auth: auth)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        let legacy = DSPiDevice(serial: Self.a, locationID: 1)
        usb.availableDevices = [legacy]
        usb.selectedDevice = legacy
        hub.usbDeviceFactory = { _ in nil }
        hub.stopsProbing = { _ in true }
        hub.usbConnectionChanged(connected: true, generation: 1)
        _ = spin(0.1) { false }
        usb.boardsLeft(terminated: [Self.a], stillPresent: nil)
        hub.usbConnectionChanged(connected: false, generation: 1)
        XCTAssertNil(hub.awaitedSerial)
        XCTAssertNil(usb.selectedDevice)
    }

    // MARK: - Remote auto-select

    func testARemoteIsAutoSelectedOnlyOnceAnExpectedBoardIsGivenUp() {
        let rig = makeRig()
        rig.hub.expectedReturnWindow = 0.4
        let fake = LinkClientFake()
        let composite = CompositeTransport(local: rig.transport, tokens: LinkTokenStore(service: "t-\(UUID())"),
                                           clientName: "T") { fake }
        let open = DiscoveredHub(id: "bridge-1", name: "Studio", kind: "console", authMode: "none",
                                 deviceCount: 1, serials: ["REMOTE0000REMOTE"], path: "/dspi/v1",
                                 tls: false, host: "10.0.0.2", port: 11915, isManual: false)
        restart(rig)
        drop(rig, Self.a, generation: 1)
        composite.updateHubs([open])
        _ = spin(0.2) { false }
        XCTAssertFalse(composite.isRemoteActive)
        XCTAssertTrue(fake.connectCalls.isEmpty)
        XCTAssertTrue(spin { composite.isRemoteActive }, "the window over, the remote is picked")
    }
}
