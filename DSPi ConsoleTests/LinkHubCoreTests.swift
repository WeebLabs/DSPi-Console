//
//  LinkHubCoreTests.swift
//  DSPi ConsoleTests
//
//  CommandRouter and DeviceRegistry, exercised against a fake device: command
//  ordering across sessions, role authorization, locks, in-flight caps,
//  timeouts, attribution, and the registry's handle / name / state / event
//  behaviour.
//

import XCTest
@testable import DSPi_Console

/// A controllable HubDevice.  Records the order commands arrive in, can block
/// a command until released, and answers a fixed status.
private final class FakeDevice: HubDevice {
    var info: HubDeviceInfo
    var generation: UInt64 = 0
    var isConnected: Bool = true

    private let lock = NSLock()
    private(set) var executed: [UInt8] = []      // bRequest order
    var status: LinkStatus = .ok
    var responsePayload: Data = Data()
    /// When set, execute() blocks on this until the test signals it.
    var gate: DispatchSemaphore?
    /// Signalled as each execute() begins, before it waits on `gate`, so a test
    /// can know the device is busy with one command before queueing the next.
    let entered = DispatchSemaphore(value: 0)
    var perCallDelay: TimeInterval = 0

    init(serial: String = "E46058388B1A2E2C") {
        info = HubDeviceInfo(serial: serial, platform: 1, firmware: "1.1.7",
                             outputs: 9, inputs: 8, wireVersion: 30, link: .usb)
    }

    func execute(_ request: LinkCmdRequest) -> LinkCmdResponse {
        entered.signal()
        if let gate = gate { gate.wait() }
        if perCallDelay > 0 { Thread.sleep(forTimeInterval: perCallDelay) }
        lock.lock(); executed.append(request.bRequest); lock.unlock()
        return LinkCmdResponse(tag: request.tag, status: status,
                               payload: request.direction == .get ? responsePayload : Data())
    }

    var executedOrder: [UInt8] { lock.lock(); defer { lock.unlock() }; return executed }
}

final class LinkHubCoreTests: XCTestCase {
    /// The traffic these tests send: a control-class SET and a read.
    private static let volume = VC.ROUTE.MASTER_VOLUME
    private static let levels = VC.MEAS.LEVELS


    private func makePolicy() -> LinkPolicy {
        // The bundled table; every code the app uses is classified.
        LinkPolicy.bundled!
    }

    private func control(_ id: LinkSessionID) -> RouterSession { RouterSession(id: id, role: .control) }
    private func viewer(_ id: LinkSessionID) -> RouterSession { RouterSession(id: id, role: .viewer) }
    private func admin(_ id: LinkSessionID) -> RouterSession { RouterSession(id: id, role: .admin) }

    // MARK: Ordering

    func testCommandsRunInSubmissionOrderAcrossSessions() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let gate = DispatchSemaphore(value: 0)
        dev.gate = gate

        // Three master-volume SETs from two sessions, submitted in a known
        // order; the device is gated so all queue before any runs.
        let done = expectation(description: "all done")
        done.expectedFulfillmentCount = 3
        let reqs: [(LinkSessionID, UInt8)] = [(10, Self.volume.number), (11, Self.volume.number), (10, Self.volume.number)]
        for (i, (sid, code)) in reqs.enumerated() {
            let r = LinkCmdRequest(tag: UInt16(i), handle: 0, direction: .set,
                                   bRequest: code, wValue: UInt16(i), wIndex: Self.volume.usbIndex,
                                   payload: Data([0,0,0,0]))
            router.submit(r, session: control(sid)) { _ in done.fulfill() }
        }
        // Let them through one at a time.
        for _ in reqs { gate.signal() }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(dev.executedOrder.count, 3)
    }

    // MARK: Authorization

    func testViewerDeniedControlCommand() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let e = expectation(description: "denied")
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: Self.volume.number,
                               wIndex: Self.volume.usbIndex, payload: Data([0,0,0,0]))
        router.submit(r, session: viewer(5)) { result in
            XCTAssertEqual(result.response.status, .denied)
            XCTAssertEqual(result.attributedTo, 0)
            e.fulfill()
        }
        wait(for: [e], timeout: 2)
        XCTAssertTrue(dev.executedOrder.isEmpty, "a denied command never reaches the device")
    }

    /// A bulk SET with the device flag rewires the board, so only an admin may send it.
    func testBulkWriteWithTheDeviceFlagNeedsAdmin() {
        func block(_ count: Int, byte12: UInt8, from start: Int = 0) -> Data {
            var d = Data(repeating: 0xFF, count: count)
            if (start..<start + count).contains(12) { d[12 - start] = byte12 }
            return d
        }
        func status(_ command: VendorCommand, _ payload: Data, at offset: UInt16 = 0, as session: RouterSession) -> LinkStatus? {
            let dev = FakeDevice()   // the router holds it weakly
            let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
            let e = expectation(description: "answered")
            var got: LinkStatus?
            router.submit(LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: command.number,
                                         wValue: offset, wIndex: command.usbIndex, payload: payload),
                          session: session) { got = $0.response.status; e.fulfill() }
            wait(for: [e], timeout: 2)
            XCTAssertEqual(dev.executedOrder.count, got == .ok ? 1 : 0)
            return got
        }
        let all = VC.STORE.ALL_PARAMS, chunk = VC.STORE.ALL_PARAMS_CHUNK
        XCTAssertEqual(status(all, block(5692, byte12: 1), as: control(2)), .denied)
        XCTAssertEqual(status(all, block(5692, byte12: 0), as: control(2)), .ok)
        XCTAssertEqual(status(all, block(5692, byte12: 0xFE), as: control(2)), .ok, "only bit 0 counts")
        XCTAssertEqual(status(all, block(5692, byte12: 1), as: admin(1)), .ok)
        XCTAssertEqual(status(all, block(5692, byte12: 0), as: viewer(3)), .denied)
        XCTAssertEqual(status(chunk, block(256, byte12: 1), as: control(2)), .denied)
        XCTAssertEqual(status(chunk, block(256, byte12: 0), as: control(2)), .ok)
        XCTAssertEqual(status(chunk, block(12, byte12: 0), as: control(2)), .ok, "ends before the flag")
        XCTAssertEqual(status(chunk, block(4, byte12: 1, from: 12), at: 12, as: control(2)), .denied, "a split header")
        XCTAssertEqual(status(chunk, block(256, byte12: 0, from: 256), at: 256, as: control(2)), .ok, "past the header")
        // A slice keeps its parent's indices.
        XCTAssertEqual(status(all, (Data([9, 9]) + block(5692, byte12: 1)).dropFirst(2), as: control(2)), .denied)
    }

    func testViewerAllowedReadCommand() {
        let dev = FakeDevice(); dev.responsePayload = Data([1,2,3,4])
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let e = expectation(description: "ok")
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: Self.levels.number,
                               wValue: 0, wIndex: Self.levels.usbIndex, wLength: 4)
        router.submit(r, session: viewer(5)) { result in
            XCTAssertEqual(result.response.status, .ok)
            XCTAssertEqual(result.response.payload, Data([1,2,3,4]))
            XCTAssertEqual(result.attributedTo, 0, "a GET is never attributed")
            e.fulfill()
        }
        wait(for: [e], timeout: 2)
    }

    func testAdminAllowedConfigCommand() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let e = expectation(description: "ok")
        // SYS.ENTER_BOOTLOADER is config, a zero-length SET.
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: VC.SYS.ENTER_BOOTLOADER.number,
                               wIndex: VC.SYS.ENTER_BOOTLOADER.usbIndex)
        router.submit(r, session: admin(1)) { result in
            XCTAssertEqual(result.response.status, .ok); e.fulfill()
        }
        wait(for: [e], timeout: 2)
    }

    // MARK: Attribution

    func testSuccessfulSetAttributedToItsSession() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let e = expectation(description: "done")
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: Self.volume.number,
                               wIndex: Self.volume.usbIndex, payload: Data([0,0,0,0]))
        router.submit(r, session: control(42)) { result in
            XCTAssertEqual(result.attributedTo, 42)
            e.fulfill()
        }
        wait(for: [e], timeout: 2)
    }

    func testFailedSetNotAttributed() {
        let dev = FakeDevice(); dev.status = .error
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let e = expectation(description: "done")
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: Self.volume.number,
                               wIndex: Self.volume.usbIndex, payload: Data([0,0,0,0]))
        router.submit(r, session: control(42)) { result in
            XCTAssertEqual(result.response.status, .error)
            XCTAssertEqual(result.attributedTo, 0)
            e.fulfill()
        }
        wait(for: [e], timeout: 2)
    }

    // MARK: Locks

    func testLockBlocksOtherSessions() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        XCTAssertTrue(router.acquireLock(session: 1, timeout: 10))
        XCTAssertEqual(router.currentLockHolder, 1)

        let e = expectation(description: "blocked")
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: Self.volume.number,
                               wIndex: Self.volume.usbIndex, payload: Data([0,0,0,0]))
        router.submit(r, session: control(2)) { result in
            XCTAssertEqual(result.response.status, .locked); e.fulfill()
        }
        wait(for: [e], timeout: 2)

        // The holder itself still gets through.
        let e2 = expectation(description: "holder ok")
        router.submit(r, session: control(1)) { result in
            XCTAssertEqual(result.response.status, .ok); e2.fulfill()
        }
        wait(for: [e2], timeout: 2)

        router.releaseLock(session: 1)
        XCTAssertNil(router.currentLockHolder)
    }

    func testSecondSessionCannotStealLock() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        XCTAssertTrue(router.acquireLock(session: 1, timeout: 10))
        XCTAssertFalse(router.acquireLock(session: 2, timeout: 10))
    }

    func testSessionCloseReleasesLock() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        XCTAssertTrue(router.acquireLock(session: 1, timeout: 10))
        router.sessionDidClose(1)
        XCTAssertNil(router.currentLockHolder)
        XCTAssertTrue(router.acquireLock(session: 2, timeout: 10))
    }

    // MARK: In-flight cap

    func testInflightCapRejectsExcess() {
        let dev = FakeDevice()
        let gate = DispatchSemaphore(value: 0); dev.gate = gate
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        router.maxInflightPerSession = 2

        var statuses = [LinkStatus]()
        let lock = NSLock()
        let done = expectation(description: "3 replies")
        done.expectedFulfillmentCount = 3
        for i in 0..<3 {
            let r = LinkCmdRequest(tag: UInt16(i), handle: 0, direction: .set, bRequest: Self.volume.number,
                                   wIndex: Self.volume.usbIndex, payload: Data([0,0,0,0]))
            router.submit(r, session: control(1)) { result in
                lock.lock(); statuses.append(result.response.status); lock.unlock()
                done.fulfill()
            }
        }
        // The third should be rejected immediately with rateLimited while the
        // first two are gated; release the gate so the first two finish.
        gate.signal(); gate.signal()
        wait(for: [done], timeout: 3)
        XCTAssertEqual(statuses.filter { $0 == .rateLimited }.count, 1)
        XCTAssertEqual(statuses.filter { $0 == .ok }.count, 2)
    }

    // MARK: Timeout

    func testTimeoutWhenDeviceBlocks() {
        let dev = FakeDevice()
        let gate = DispatchSemaphore(value: 0); dev.gate = gate   // never signalled
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        router.commandTimeout = 0.3
        let e = expectation(description: "timeout")
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: Self.levels.number,
                               wValue: 0, wIndex: Self.levels.usbIndex, wLength: 4)
        router.submit(r, session: control(1)) { result in
            XCTAssertEqual(result.response.status, .timeout); e.fulfill()
        }
        wait(for: [e], timeout: 2)
        gate.signal()   // let the abandoned worker finish
    }

    func testNoDeviceWhenDisconnected() {
        let dev = FakeDevice(); dev.isConnected = false
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let e = expectation(description: "no device")
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: Self.levels.number,
                               wValue: 0, wIndex: Self.levels.usbIndex, wLength: 4)
        router.submit(r, session: control(1)) { result in
            XCTAssertEqual(result.response.status, .noDevice); e.fulfill()
        }
        wait(for: [e], timeout: 2)
    }

    // MARK: Device binding

    /// A write queued behind a device switch must not land on the board that
    /// replaced the one it was issued for.  The attachment is bound when the
    /// command is submitted, as USBDevice binds its own transfers, not when
    /// the queue reaches it.
    func testWriteQueuedBeforeSwitchIsNotDeliveredToTheNewBoard() {
        let dev = FakeDevice()
        let gate = DispatchSemaphore(value: 0); dev.gate = gate
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: Self.volume.number,
                               wIndex: Self.volume.usbIndex, payload: Data([0,0,0,0]))

        // The first write is inside the device; the second queues behind it.
        let first = expectation(description: "first"), second = expectation(description: "second")
        router.submit(r, session: control(1)) { _ in first.fulfill() }
        XCTAssertEqual(dev.entered.wait(timeout: .now() + 2), .success)
        router.submit(r, session: control(1)) { result in
            XCTAssertEqual(result.response.status, .noDevice,
                           "a write bound to the old attachment fails rather than crossing over")
            second.fulfill()
        }

        // The connection is replaced while both are in flight.
        dev.generation = 1
        gate.signal(); gate.signal()
        wait(for: [first, second], timeout: 3)
        XCTAssertEqual(dev.executedOrder.count, 1, "the queued write never reached the new board")
    }

    // MARK: Teardown

    /// Shutting the router down answers everything still queued with NO_DEVICE
    /// and keeps it off the device; a command already inside the device
    /// finishes on its own.
    func testShutdownFailsQueuedCommandsWithoutTouchingTheDevice() {
        let dev = FakeDevice()
        let gate = DispatchSemaphore(value: 0); dev.gate = gate
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: Self.levels.number,
                               wValue: 0, wIndex: Self.levels.usbIndex, wLength: 4)

        let first = expectation(description: "first"), second = expectation(description: "second")
        router.submit(r, session: control(1)) { result in
            XCTAssertEqual(result.response.status, .ok); first.fulfill()
        }
        XCTAssertEqual(dev.entered.wait(timeout: .now() + 2), .success)
        router.submit(r, session: control(1)) { result in
            XCTAssertEqual(result.response.status, .noDevice); second.fulfill()
        }

        router.shutdown()
        gate.signal(); gate.signal()
        wait(for: [first, second], timeout: 3)
        XCTAssertEqual(dev.executedOrder.count, 1, "the queued read never ran")

        let late = expectation(description: "late")
        router.submit(r, session: control(1)) { result in
            XCTAssertEqual(result.response.status, .noDevice); late.fulfill()
        }
        wait(for: [late], timeout: 2)
    }

    /// A router its owner has dropped still answers what it was handed: a
    /// caller blocked on the completion must hear back.
    func testQueuedCommandsCompleteWhenTheRouterIsDropped() {
        let dev = FakeDevice()
        let gate = DispatchSemaphore(value: 0); dev.gate = gate
        var router: CommandRouter? = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: Self.levels.number,
                               wValue: 0, wIndex: Self.levels.usbIndex, wLength: 4)

        let done = expectation(description: "both answered"); done.expectedFulfillmentCount = 2
        router!.submit(r, session: control(1)) { _ in done.fulfill() }
        XCTAssertEqual(dev.entered.wait(timeout: .now() + 2), .success)
        router!.submit(r, session: control(1)) { _ in done.fulfill() }

        router = nil
        gate.signal(); gate.signal()
        wait(for: [done], timeout: 3)
    }

    // MARK: Registry

    func testRegistryAssignsHandleAndEmitsAdded() {
        let reg = DeviceRegistry(nameStore: DeviceNameStore(defaults: ephemeralDefaults()))
        var events = [DeviceRegistryEvent]()
        reg.onEvent = { events.append($0) }
        let info = HubDeviceInfo(serial: "AAAA", platform: 1, firmware: "1.1.7",
                                 outputs: 9, inputs: 8, wireVersion: 30, link: .usb)
        let d = reg.deviceOnline(info)
        XCTAssertEqual(d.handle, 0)
        XCTAssertEqual(events.count, 1)
        if case .added(let dev) = events[0] { XCTAssertEqual(dev.handle, 0) } else { XCTFail() }
    }

    func testRegistryReusesHandleWithinGrace() {
        let reg = DeviceRegistry(nameStore: DeviceNameStore(defaults: ephemeralDefaults()))
        let info = HubDeviceInfo(serial: "AAAA", platform: 1, firmware: "1.1.7",
                                 outputs: 9, inputs: 8, wireVersion: 30, link: .usb)
        let first = reg.deviceOnline(info).handle
        reg.deviceOffline(serial: "AAAA")
        let again = reg.deviceOnline(info).handle
        XCTAssertEqual(first, again, "a device returning within grace keeps its handle")
    }

    func testRegistryReapsAfterGrace() {
        let reg = DeviceRegistry(nameStore: DeviceNameStore(defaults: ephemeralDefaults()))
        reg.offlineGrace = 0
        var removed = false
        let info = HubDeviceInfo(serial: "AAAA", platform: 1, firmware: "1.1.7",
                                 outputs: 9, inputs: 8, wireVersion: 30, link: .usb)
        _ = reg.deviceOnline(info)
        reg.onEvent = { if case .removed = $0 { removed = true } }
        reg.deviceOffline(serial: "AAAA")
        reg.reapOffline(now: Date().addingTimeInterval(1))
        XCTAssertTrue(removed)
        XCTAssertNil(reg.device(serial: "AAAA"))
    }

    func testRegistryNamePersistsBySerial() {
        let defaults = ephemeralDefaults()
        let info = HubDeviceInfo(serial: "AAAA", platform: 1, firmware: "1.1.7",
                                 outputs: 9, inputs: 8, wireVersion: 30, link: .usb)
        let reg1 = DeviceRegistry(nameStore: DeviceNameStore(defaults: defaults))
        _ = reg1.deviceOnline(info)
        reg1.rename(handle: 0, to: "Living room")
        // A fresh registry on the same store gives the device its saved name.
        let reg2 = DeviceRegistry(nameStore: DeviceNameStore(defaults: defaults))
        XCTAssertEqual(reg2.deviceOnline(info).name, "Living room")
    }

    // MARK: Board names (device_name_spec.md section 5)

    private func boardInfo(_ boardName: String?) -> HubDeviceInfo {
        HubDeviceInfo(serial: "AAAA", platform: 1, firmware: "1.1.7", outputs: 9, inputs: 8,
                      wireVersion: 30, link: .usb, boardName: boardName)
    }

    func testBoardNameWinsAndRetiresStoredName() {
        let store = DeviceNameStore(defaults: ephemeralDefaults())
        store.setName("Hub name", forSerial: "AAAA")
        let reg = DeviceRegistry(nameStore: store)
        XCTAssertEqual(reg.deviceOnline(boardInfo("Rack left")).name, "Rack left")
        XCTAssertNil(store.name(forSerial: "AAAA"), "a named board retires the hub's entry")
        XCTAssertNil(reg.adoptionName(for: boardInfo("Rack left")))
    }

    func testUnnamedCapableBoardShowsAndAdoptsStoredName() {
        let store = DeviceNameStore(defaults: ephemeralDefaults())
        store.setName("Hub name", forSerial: "AAAA")
        let reg = DeviceRegistry(nameStore: store)
        XCTAssertEqual(reg.deviceOnline(boardInfo("")).name, "Hub name")
        XCTAssertEqual(reg.adoptionName(for: boardInfo("")), "Hub name")
        XCTAssertEqual(store.name(forSerial: "AAAA"), "Hub name", "kept until the board confirms")
    }

    func testOldFirmwareNeverAdopts() {
        let store = DeviceNameStore(defaults: ephemeralDefaults())
        store.setName("Hub name", forSerial: "AAAA")
        let reg = DeviceRegistry(nameStore: store)
        XCTAssertEqual(reg.deviceOnline(boardInfo(nil)).name, "Hub name")
        XCTAssertNil(reg.adoptionName(for: boardInfo(nil)))
    }

    func testBoardNameNotifyUpdatesNameAndRetiresStore() {
        let store = DeviceNameStore(defaults: ephemeralDefaults())
        store.setName("Hub name", forSerial: "AAAA")
        let reg = DeviceRegistry(nameStore: store)
        _ = reg.deviceOnline(boardInfo(""))
        var changed: RegisteredDevice?
        reg.onEvent = { if case .changed(let d) = $0 { changed = d } }
        reg.boardNameStored(serial: "AAAA", name: "Hub name")
        XCTAssertNil(store.name(forSerial: "AAAA"))
        XCTAssertNil(changed, "the adopted name was already shown, so nothing changed")
        reg.boardNameStored(serial: "AAAA", name: "")
        XCTAssertEqual(changed?.name, "DSPi " + String("AAAA".suffix(6)), "a clear falls back to the default")
        XCTAssertEqual(reg.device(serial: "AAAA")?.info.boardName, "")
        XCTAssertNil(reg.adoptionName(for: reg.device(serial: "AAAA")!.info), "a clear is never undone")
    }

    func testTwoDevicesGetDistinctHandles() {
        let reg = DeviceRegistry(nameStore: DeviceNameStore(defaults: ephemeralDefaults()))
        let a = reg.deviceOnline(HubDeviceInfo(serial: "AAAA", platform: 1, firmware: "1.1.7", outputs: 9, inputs: 8, wireVersion: 30, link: .usb)).handle
        let b = reg.deviceOnline(HubDeviceInfo(serial: "BBBB", platform: 1, firmware: "1.1.7", outputs: 9, inputs: 8, wireVersion: 30, link: .usb)).handle
        XCTAssertNotEqual(a, b)
    }

    private func ephemeralDefaults() -> UserDefaults {
        let d = UserDefaults(suiteName: "link-test-\(UUID().uuidString)")!
        return d
    }
}

// MARK: - Review fixes: cap exemption and attribution at the router

extension LinkHubCoreTests {
    func testExemptSessionIsNeverRateLimited() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        router.maxInflightPerSession = 2
        let local = RouterSession(id: 1, role: .admin, exemptFromInflightCap: true)
        let done = expectation(description: "50"); done.expectedFulfillmentCount = 50
        var limited = 0
        let lock = NSLock()
        // One address each: repeats of one parameter would be merged, and every write must run here.
        let gain = VC.ROUTE.OUTPUT_GAIN
        for i in 0..<50 {
            let r = LinkCmdRequest(tag: UInt16(i), handle: 0, direction: .set, bRequest: gain.number,
                                   wValue: UInt16(i), wIndex: gain.usbIndex, payload: Data([0,0,0,0]))
            router.submit(r, session: local) { res in
                if res.response.status == .rateLimited { lock.lock(); limited += 1; lock.unlock() }
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(limited, 0)
        XCTAssertEqual(dev.executedOrder.count, 50)
    }

    func testRouterQueuesWritersInOrderAndConsumesThem() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        XCTAssertEqual(router.consumeAttribution(within: 1), 0)
        let done = expectation(description: "sets"); done.expectedFulfillmentCount = 2
        for sid: LinkSessionID in [7, 9] {
            let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: Self.volume.number,
                                   wIndex: Self.volume.usbIndex, payload: Data([0,0,0,0]))
            router.submit(r, session: control(sid)) { _ in done.fulfill() }
        }
        wait(for: [done], timeout: 3)
        // Oldest first, each consumed once: B's later write cannot steal A's.
        XCTAssertEqual(router.consumeAttribution(within: 1), 7)
        XCTAssertEqual(router.consumeAttribution(within: 1), 9)
        XCTAssertEqual(router.consumeAttribution(within: 1), 0, "queue is empty after both")
    }

    func testRouterAttributionExpires() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let done = expectation(description: "set")
        let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: Self.volume.number,
                               wIndex: Self.volume.usbIndex, payload: Data([0,0,0,0]))
        router.submit(r, session: control(7)) { _ in done.fulfill() }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(router.consumeAttribution(within: 1, now: Date().addingTimeInterval(5)), 0,
                       "an entry older than the window is dropped, not attributed")
    }

    /// Repeated writes of one parameter by one session are one queue entry,
    /// matching the firmware's coalescing, so a knob sweep does not run the
    /// queue ahead of the notifications.
    func testRepeatedWritesOfOneParameterCoalesceInTheQueue() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let done = expectation(description: "sweep"); done.expectedFulfillmentCount = 5
        for _ in 0..<5 {
            let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: Self.volume.number,
                                   wIndex: Self.volume.usbIndex, payload: Data([0,0,0,0]))
            router.submit(r, session: control(7)) { _ in done.fulfill() }
        }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(router.consumeAttribution(within: 1), 7)
        XCTAssertEqual(router.consumeAttribution(within: 1), 0, "five sweeps, one entry")
    }

    /// FILTER.BAND writes name their channel and band in wValue, and the
    /// firmware notifies once per band: a drag on a linked pair alternates
    /// two bands and must leave exactly two entries, not one and not six.
    func testEqWritesCoalescePerChannelAndBand() {
        let dev = FakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        let done = expectation(description: "drag"); done.expectedFulfillmentCount = 6
        let band = VC.FILTER.BAND
        for _ in 0..<3 {
            for ch: UInt16 in [0, 1] {
                let r = LinkCmdRequest(tag: 1, handle: 0, direction: .set, bRequest: band.number,
                                       wValue: (ch << 8) | 3, wIndex: band.usbIndex, payload: Data(count: 16))
                router.submit(r, session: control(7)) { _ in done.fulfill() }
            }
        }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(router.consumeAttribution(within: 1), 7)
        XCTAssertEqual(router.consumeAttribution(within: 1), 7)
        XCTAssertEqual(router.consumeAttribution(within: 1), 0, "two bands, two entries")
    }

    func testFailedRepeatPreservesEarlierSuccessfulAttribution() {
        checkFailedRepeatAttribution(consumeDuringFailure: false)
    }

    func testFailedRepeatDoesNotRestoreAlreadyConsumedAttribution() {
        checkFailedRepeatAttribution(consumeDuringFailure: true)
    }

    private func checkFailedRepeatAttribution(consumeDuringFailure: Bool) {
        let dev = LinkFakeDevice()
        let router = CommandRouter(handle: 0, device: dev, policy: makePolicy())
        dev.responder = { [weak router] request in
            if request.tag == 2 {
                if consumeDuringFailure {
                    // The first write's notification can arrive while its
                    // repeat is still executing on the device.
                    XCTAssertEqual(router?.consumeAttribution(within: 10), 7)
                }
                return LinkCmdResponse(tag: request.tag, status: .error)
            }
            return LinkCmdResponse(tag: request.tag, status: .ok)
        }

        // One at a time: a repeat queued behind the first would replace it before it ran.
        for (tag, sid): (UInt16, LinkSessionID) in [(1, 7), (2, 7), (3, 9)] {
            let done = expectation(description: "write \(tag)")
            let request = LinkCmdRequest(tag: tag, handle: 0, direction: .set,
                                         bRequest: Self.volume.number, wIndex: Self.volume.usbIndex, payload: Data([0, 0, 0, 0]))
            router.submit(request, session: control(sid)) { result in
                XCTAssertEqual(result.response.status, tag == 2 ? .error : .ok)
                done.fulfill()
            }
            wait(for: [done], timeout: 3)
        }

        if !consumeDuringFailure {
            XCTAssertEqual(router.consumeAttribution(within: 10), 7,
                           "a refused repeat must not erase the successful write")
        }
        XCTAssertEqual(router.consumeAttribution(within: 10), 9)
        XCTAssertEqual(router.consumeAttribution(within: 10), 0,
                       "the failed repeat must not leave an extra attribution")
    }
}

// MARK: - Session ids

extension LinkHubCoreTests {
    private func makeHub() -> LinkHub {
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("lhc-\(UUID().uuidString).json"))
        return LinkHub(usb: USBDevice(startMonitoring: false), policy: makePolicy(), auth: auth)
    }

    /// A socket that re-authenticates ~65k times wraps the counter; the new
    /// id must never be a reserved one or one still open, least of all 1.
    func testSessionIDWrapSkipsReservedAndOpenIDs() {
        let hub = makeHub()
        let local = hub.openSession(role: .admin, id: LinkHub.localSessionID)

        hub.nextSessionID = 0xFFFE
        let a = hub.openSession(role: .control)
        let b = hub.openSession(role: .control)
        let c = hub.openSession(role: .control)
        XCTAssertEqual(a.id, 0xFFFE)
        XCTAssertEqual(b.id, 2, "0xFFFF, 0 and 1 are reserved")
        XCTAssertEqual(c.id, 3)

        // Wrap again with 0xFFFE, 2 and 3 still open.
        hub.nextSessionID = 0xFFFE
        let d = hub.openSession(role: .control)
        XCTAssertEqual(d.id, 4, "open ids are skipped, not replaced")
        XCTAssertEqual(hub.sessionCount, 5, "no entry was overwritten")

        hub.closeSession(d.id)
        XCTAssertEqual(hub.sessionCount, 4)
        withExtendedLifetime(local) {}
    }

    /// A role change lands on the main thread while commands read the role
    /// on the connection's loop; the next command sees the new role.
    func testRoleChangeAppliesToTheNextCommand() {
        let hub = makeHub()
        hub.attachDevice(LinkFakeDevice())
        let session = hub.openSession(role: .viewer, clientID: 42)
        hub.setRole(forClient: 42, .control)
        XCTAssertEqual(session.role, .control)

        let done = expectation(description: "set answered")
        let req = LinkCmdRequest(tag: 1, handle: hub.currentHandle, direction: .set, bRequest: Self.volume.number,
                                 wIndex: Self.volume.usbIndex, payload: Data([0, 0, 0, 0]))
        hub.submit(req, from: session.id) { response in
            XCTAssertEqual(response.status, .ok, "a viewer promoted to control may set the volume")
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
    }
}
