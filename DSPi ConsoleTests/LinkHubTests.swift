//
//  LinkHubTests.swift
//  DSPi ConsoleTests
//
//  The hub glue with no device attached: session identity, the safe answers
//  the hub gives before a device connects, and lock arbitration across two
//  sessions.  The full command/notification round trip needs hardware and is
//  covered by LinkHubHardwareTests.
//

import XCTest
@testable import DSPi_Console

final class LinkHubTests: XCTestCase {

    private func makeHub() -> LinkHub {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("link-hub-test-\(UUID().uuidString).json"))
        return LinkHub(usb: usb, policy: LinkPolicy.bundled ?? LinkPolicy.empty, auth: auth)
    }

    func testLocalSessionIsSessionOne() {
        let hub = makeHub()
        let local = hub.openSession(role: .admin, id: 1)
        XCTAssertEqual(local.id, 1)
    }

    func testRemoteSessionsGetDistinctIDs() {
        let hub = makeHub()
        let a = hub.openSession(role: .control)
        let b = hub.openSession(role: .control)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertGreaterThanOrEqual(a.id, 2, "remote ids start above the local session")
    }

    func testSubmitBeforeConnectIsNoDevice() {
        let hub = makeHub()
        let s = hub.openSession(role: .admin)
        let e = expectation(description: "noDevice")
        let req = LinkCmdRequest(tag: 1, handle: 0, direction: .get,
                                 bRequest: 0x50, wValue: 9, wIndex: 2, wLength: 4)
        hub.submit(req, from: s.id) { response in
            XCTAssertEqual(response.status, .noDevice)
            e.fulfill()
        }
        wait(for: [e], timeout: 2)
    }

    func testSubmitFromUnknownSessionIsNoDevice() {
        let hub = makeHub()
        let e = expectation(description: "noDevice")
        let req = LinkCmdRequest(tag: 1, handle: 0, direction: .get,
                                 bRequest: 0x50, wValue: 9, wIndex: 2, wLength: 4)
        hub.submit(req, from: 999) { response in
            XCTAssertEqual(response.status, .noDevice); e.fulfill()
        }
        wait(for: [e], timeout: 2)
    }

    func testSnapshotAbsentBeforeConnect() {
        let hub = makeHub()
        XCTAssertNil(hub.currentSnapshot())
    }

    func testLockFailsWithNoDevice() {
        let hub = makeHub()
        let s = hub.openSession(role: .admin)
        XCTAssertFalse(hub.acquireLock(session: s.id, timeout: 5),
                       "there is no router to lock until a device attaches")
    }

    /// Spec 7.6: with no device there is nothing to poll; the session hears
    /// no_device rather than an ok granting 0 Hz.
    func testPollSubscribeIsNoDeviceWithNoDevice() {
        let hub = makeHub()
        let s = hub.openSession(role: .control)
        let spec = PollScheduler.PollSpec(handle: 0, req: 0x50, wValue: 9, wIndex: 2, len: 27)
        XCTAssertNil(hub.subscribePolls(session: s.id, requests: [(slot: 0, spec: spec, hz: 10)]))
    }

    func testCloseSessionIsSafe() {
        let hub = makeHub()
        let s = hub.openSession(role: .control)
        hub.closeSession(s.id)
        // A second close and a submit afterwards must not crash.
        hub.closeSession(s.id)
        let e = expectation(description: "noDevice")
        let req = LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: 0x50,
                                 wValue: 9, wIndex: 2, wLength: 4)
        hub.submit(req, from: s.id) { r in XCTAssertEqual(r.status, .noDevice); e.fulfill() }
        wait(for: [e], timeout: 2)
    }

    func testDeviceEventReachesSession() {
        let hub = makeHub()
        let s = hub.openSession(role: .control)
        var events = [DeviceRegistryEvent]()
        s.onDeviceEvent = { events.append($0) }
        // Drive the registry directly; the hub relays its events to sessions.
        let info = HubDeviceInfo(serial: "TESTSERIAL01", platform: 1, firmware: "1.1.7",
                                 outputs: 9, inputs: 8, wireVersion: 30, link: .usb)
        hub.registry.deviceOnline(info)
        XCTAssertTrue(events.contains { if case .added = $0 { return true }; return false })
    }

    // MARK: poll.error (spec 8.4)

    /// Three failures in a row of a subscribed poll reach its session as one
    /// poll.error naming the slot, with the spec 7.1 code for the status.
    func testFailingPollSendsOnePollError() {
        let hub = makeHub()
        let device = LinkFakeDevice()
        device.status = .vcBusy
        hub.attachDevice(device)
        let s = hub.openSession(role: .control)
        let lock = NSLock()
        var events: [LinkPollError] = []
        let got = expectation(description: "poll.error")
        got.assertForOverFulfill = false
        s.onPollError = { e in lock.lock(); events.append(e); lock.unlock(); got.fulfill() }
        let spec = PollScheduler.PollSpec(handle: 0, req: VC.MEAS.LEVELS.number, wValue: 0,
                                          wIndex: VC.MEAS.LEVELS.usbIndex, len: 41)
        let granted = hub.subscribePolls(session: s.id, requests: [(slot: 3, spec: spec, hz: 20)])
        XCTAssertGreaterThan(granted?.first?.grantedHz ?? 0, 0)
        wait(for: [got], timeout: 3)
        Thread.sleep(forTimeInterval: 0.3)   // further failures must not repeat it
        lock.lock(); let seen = events; lock.unlock()
        XCTAssertEqual(seen.count, 1, "one event per failure episode")
        XCTAssertEqual(seen.first?.handle, 0)
        XCTAssertEqual(seen.first?.slot, 3)
        XCTAssertEqual(seen.first?.code, LinkErrorCode.busy)
        hub.closeSession(s.id)
        hub.detachDevice()
    }

    func testPollErrorCodesUseTheSpecVocabulary() {
        XCTAssertEqual(LinkHub.pollErrorCode(.noDevice), "no_device")
        XCTAssertEqual(LinkHub.pollErrorCode(.vcBusy), "busy")
        XCTAssertEqual(LinkHub.pollErrorCode(.timeout), "busy")
        XCTAssertEqual(LinkHub.pollErrorCode(.rateLimited), "rate_limited")
        XCTAssertEqual(LinkHub.pollErrorCode(.locked), "locked")
        XCTAssertEqual(LinkHub.pollErrorCode(.vcUnknown), "unsupported")
        XCTAssertEqual(LinkHub.pollErrorCode(.vcValue), "internal")
    }
}

// MARK: - Spec conformance, hub side

/// Collects values from callbacks that run on hub queues.
final class LinkLockedBox<T> {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

func linkWaitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

extension LinkHubTests {
    private func levels(handle: UInt8 = 0) -> PollScheduler.PollSpec {
        PollScheduler.PollSpec(handle: handle, req: VC.MEAS.LEVELS.number, wValue: 0,
                               wIndex: VC.MEAS.LEVELS.usbIndex, len: 41)
    }

    private func info(_ serial: String) -> HubDeviceInfo {
        HubDeviceInfo(serial: serial, platform: 1, firmware: "1.1.7", outputs: 9, inputs: 8,
                      wireVersion: 30, link: .usb)
    }

    private func bulkBlob() -> Data {
        var d = Data(count: Int(BULK_PARAMS_SIZE)); d[0] = UInt8(WIRE_FORMAT_VERSION); return d
    }

    // MARK: POLL tag (spec 8.4)

    func testPollFramesCarryAPerSessionSequence() {
        let hub = makeHub()
        let device = LinkFakeDevice()
        device.responsePayload = Data(repeating: 1, count: 41)
        hub.attachDevice(device)
        let a = hub.openSession(role: .control), b = hub.openSession(role: .control)
        let tagsA = LinkLockedBox<UInt16>(), tagsB = LinkLockedBox<UInt16>()
        a.onPoll = { tagsA.add($0.tag) }
        b.onPoll = { tagsB.add($0.tag) }
        XCTAssertNotNil(hub.subscribePolls(session: a.id, requests: [(slot: 0, spec: levels(), hz: 20)]))
        XCTAssertTrue(linkWaitUntil(3) { tagsA.all.count >= 2 })
        XCTAssertNotNil(hub.subscribePolls(session: b.id, requests: [(slot: 1, spec: levels(), hz: 20)]))
        XCTAssertTrue(linkWaitUntil(3) { tagsA.all.count >= 5 && tagsB.all.count >= 3 })
        hub.closeSession(a.id); hub.closeSession(b.id); hub.detachDevice()
        let seenA = tagsA.all, seenB = tagsB.all
        XCTAssertEqual(seenA, (0..<UInt16(seenA.count)).map { $0 }, "a counts from 0 without gaps")
        XCTAssertEqual(seenB, (0..<UInt16(seenB.count)).map { $0 }, "b has its own sequence")
    }

    // MARK: poll.subscribe handle (spec 7.6)

    func testPollSubscribeForAnotherHandleIsNoDevice() {
        let hub = makeHub()
        hub.attachDevice(LinkFakeDevice())
        let s = hub.openSession(role: .control)
        XCTAssertNil(hub.subscribePolls(session: s.id, requests: [(slot: 0, spec: levels(handle: 9), hz: 10)]))
        XCTAssertNil(hub.subscribePolls(session: s.id, handle: 9, requests: []))
        XCTAssertNotNil(hub.subscribePolls(session: s.id, handle: hub.currentHandle,
                                           requests: [(slot: 0, spec: levels(), hz: 10)]))
        hub.closeSession(s.id); hub.detachDevice()
    }

    // MARK: Locks (spec 7.7)

    func testLockNamesItsHandle() {
        let hub = makeHub()
        let s = hub.openSession(role: .control)
        XCTAssertEqual(hub.acquireLock(session: s.id, handle: 0, timeout: 5), .noDevice, "no device attached")
        hub.attachDevice(LinkFakeDevice())
        XCTAssertEqual(hub.acquireLock(session: s.id, handle: 9, timeout: 5), .noDevice)
        XCTAssertEqual(hub.releaseLock(session: s.id, handle: 9), .noDevice)
        XCTAssertEqual(hub.acquireLock(session: s.id, handle: hub.currentHandle, timeout: 5), .ok)
        XCTAssertEqual(hub.releaseLock(session: s.id, handle: hub.currentHandle), .ok)
        hub.detachDevice()
    }

    func testLegacyBoardTakesNoLock() throws {
        let hub = makeHub()
        hub.listLegacy(info("LEGACY0000000001"))
        let s = hub.openSession(role: .control)
        let handle = try XCTUnwrap(hub.registry.device(serial: "LEGACY0000000001")?.handle)
        XCTAssertEqual(hub.acquireLock(session: s.id, handle: handle, timeout: 5), .unsupported)
    }

    /// An expired lock must not leave device.changed naming its holder.
    func testExpiredLockClearsLockedBy() {
        let hub = makeHub()
        hub.attachDevice(LinkFakeDevice())
        let s = hub.openSession(role: .control)
        let events = LinkLockedBox<DeviceRegistryEvent>()
        s.onDeviceEvent = { events.add($0) }
        let handle = hub.currentHandle
        XCTAssertEqual(hub.acquireLock(session: s.id, handle: handle, timeout: 0.1), .ok)
        XCTAssertEqual(hub.registry.device(handle: handle)?.lockedBy, s.id)
        XCTAssertTrue(linkWaitUntil(2) { hub.registry.device(handle: handle)?.lockedBy == nil },
                      "the lapsed lock is cleared without any further command")
        guard case .changed(let last)? = events.all.last else { return XCTFail("expected device.changed") }
        XCTAssertNil(last.lockedBy)
        hub.detachDevice()
    }

    // MARK: RESYNC reason 1 (spec 8.6)

    func testResyncReasonOneIsSentWhenTheDeviceComesBack() {
        let hub = makeHub()
        hub.attachDevice(LinkFakeDevice())
        let remote = hub.openSession(role: .control)
        let local = hub.openSession(role: .admin, id: LinkHub.localSessionID)
        let remoteResyncs = LinkLockedBox<LinkResyncFrame>(), localResyncs = LinkLockedBox<LinkResyncFrame>()
        remote.onResync = { remoteResyncs.add($0) }
        local.onResync = { localResyncs.add($0) }

        hub.detachDevice()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(remoteResyncs.all.isEmpty, "a detach sends no RESYNC")

        hub.attachDevice(LinkFakeDevice())   // the same serial, back again
        XCTAssertTrue(linkWaitUntil(2) { remoteResyncs.all.count == 1 })
        XCTAssertEqual(remoteResyncs.all.first, LinkResyncFrame(handle: hub.currentHandle, reason: 1))

        hub.attachDevice(LinkFakeDevice(serial: "NEWBOARD00000001"))   // never seen before
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(remoteResyncs.all.count, 1, "a device seen for the first time is not reattached")
        XCTAssertTrue(localResyncs.all.isEmpty, "the local UI re-reads on attach by itself")
        hub.detachDevice()
    }

    // MARK: Notifications need an attached device

    func testNotificationsWithoutAnAttachedDeviceAreDropped() {
        let hub = makeHub()
        let s = hub.openSession(role: .control)
        let notes = LinkLockedBox<LinkNotifyFrame>()
        s.onNotify = { notes.add($0) }
        let note = LinkNotification(packet: makeParamChangedPacket(source: 5), origin: 0, receivedAt: Date())

        hub.ingest(note)                                  // still probing
        hub.listLegacy(info("LEGACY0000000001"))
        hub.ingest(note)                                  // a legacy board is never attached
        hub.attachDevice(LinkFakeDevice(serial: "PAGED00000000001"))
        hub.ingest(note)

        XCTAssertTrue(linkWaitUntil(2) { notes.all.count == 1 })
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(notes.all.count, 1, "only the attached device's packet is relayed")
        XCTAssertEqual(notes.all.first?.handle, hub.currentHandle)
        XCTAssertNotEqual(hub.currentHandle, hub.registry.device(serial: "LEGACY0000000001")?.handle)
        hub.detachDevice()
    }

    // MARK: Shared devices (spec 3.1, 3.2)

    func testSharedDevicesAreOnlyOnlineAndDrivable() {
        let hub = makeHub()
        hub.attachDevice(LinkFakeDevice(serial: "AAAA000000000001"))
        XCTAssertEqual(hub.sharedDeviceSerials, ["AAAA000000000001"])
        hub.detachDevice()
        XCTAssertEqual(hub.registry.devices.count, 1, "still listed inside its grace")
        XCTAssertEqual(hub.sharedDeviceSerials, [], "but not shared")
        hub.listLegacy(info("BBBB000000000001"))
        XCTAssertEqual(hub.registry.devices.count, 2)
        XCTAssertEqual(hub.sharedDeviceSerials, [], "a legacy board is listed but not shared")
    }

    // MARK: Snapshot (spec 7.5)

    func testFailedWarmReadIsRetried() {
        let hub = makeHub()
        hub.snapshotRetryDelays = [0.05, 0.05]
        let device = LinkFakeDevice()
        let blob = bulkBlob()
        let reads = LinkLockedBox<Int>()
        device.responder = { req in
            guard req.commandID == VC.STORE.ALL_PARAMS.id else { return LinkCmdResponse(tag: req.tag, status: .ok) }
            reads.add(1)
            return reads.all.count == 1 ? LinkCmdResponse(tag: req.tag, status: .vcBusy)
                                        : LinkCmdResponse(tag: req.tag, status: .ok, payload: blob)
        }
        hub.attachDevice(device)
        XCTAssertTrue(linkWaitUntil(3) { hub.currentSnapshot() != nil }, "the busy read is tried again")
        XCTAssertEqual(reads.all.count, 2)
        hub.detachDevice()
    }

    func testColdCacheIsReadOnDemand() {
        let hub = makeHub()
        hub.snapshotRetryDelays = []
        let device = LinkFakeDevice()
        let blob = bulkBlob()
        let reads = LinkLockedBox<Int>()
        device.responder = { req in
            guard req.commandID == VC.STORE.ALL_PARAMS.id else { return LinkCmdResponse(tag: req.tag, status: .ok) }
            reads.add(1)
            return reads.all.count == 1 ? LinkCmdResponse(tag: req.tag, status: .timeout)
                                        : LinkCmdResponse(tag: req.tag, status: .ok, payload: blob)
        }
        hub.attachDevice(device)
        XCTAssertTrue(linkWaitUntil(2) { reads.all.count == 1 })
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertNil(hub.currentSnapshot(), "the warm read failed and is not retried here")

        let s = hub.openSession(role: .viewer)
        let done = expectation(description: "snapshot")
        var got: Result<DeviceSnapshot, LinkStatus>?
        hub.snapshot(handle: hub.currentHandle, for: s.id) { got = $0; done.fulfill() }
        wait(for: [done], timeout: 3)
        guard case .success(let snap)? = got else { return XCTFail("expected a snapshot, got \(String(describing: got))") }
        XCTAssertEqual(snap.wireVersion, WIRE_FORMAT_VERSION)
        XCTAssertEqual(snap.bulk, blob)
        XCTAssertNotNil(hub.currentSnapshot(), "the on-demand read warms the cache")
        hub.detachDevice()
    }

    func testSnapshotForAnotherHandleIsNoDevice() {
        let hub = makeHub()
        hub.attachDevice(LinkFakeDevice())
        let s = hub.openSession(role: .viewer)
        let done = expectation(description: "snapshot")
        var got: Result<DeviceSnapshot, LinkStatus>?
        hub.snapshot(handle: 9, for: s.id) { got = $0; done.fulfill() }
        wait(for: [done], timeout: 2)
        guard case .failure(let status)? = got else { return XCTFail("expected a failure") }
        XCTAssertEqual(status, .noDevice)
        hub.detachDevice()
    }

    // MARK: Stats (spec 7.9)

    func testDeviceStatsCountCommandsAndErrors() throws {
        let hub = makeHub()
        let device = LinkFakeDevice()
        let blob = bulkBlob()
        let failing = LinkLockedBox<Bool>()
        device.responder = { req in
            if req.commandID == VC.STORE.ALL_PARAMS.id {
                return LinkCmdResponse(tag: req.tag, status: .ok, payload: blob)
            }
            return LinkCmdResponse(tag: req.tag, status: failing.all.isEmpty ? .ok : .vcValue)
        }
        hub.attachDevice(device)
        XCTAssertTrue(linkWaitUntil(2) { hub.currentSnapshot() != nil })
        let before = try XCTUnwrap(hub.deviceStats().first)
        let s = hub.openSession(role: .control)
        let done = expectation(description: "answered")
        done.expectedFulfillmentCount = 3
        let get = LinkCmdRequest(tag: 1, handle: hub.currentHandle, direction: .get, bRequest: VC.MEAS.LEVELS.number,
                                 wValue: 0, wIndex: VC.MEAS.LEVELS.usbIndex, wLength: 41)
        hub.submit(get, from: s.id) { _ in done.fulfill() }
        hub.submit(get, from: s.id) { _ in
            failing.add(true)
            hub.submit(get, from: s.id) { _ in done.fulfill() }
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
        let after = try XCTUnwrap(hub.deviceStats().first)
        XCTAssertEqual(after.handle, Int(hub.currentHandle))
        XCTAssertEqual((after.cmds ?? 0) - (before.cmds ?? 0), 3)
        XCTAssertEqual((after.errors ?? 0) - (before.errors ?? 0), 1)
        XCTAssertGreaterThanOrEqual(after.avgRttMs ?? -1, 0)
        XCTAssertEqual(after.notifyDropped, 0)
        hub.detachDevice()
        XCTAssertTrue(hub.deviceStats().isEmpty, "no device, no device stats")
    }

    /// notify_dropped restarts at each attach, like the other counters.
    func testNotifyDroppedCountsOnlyThisAttachment() throws {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("link-hub-test-\(UUID().uuidString).json"))
        let hub = LinkHub(usb: usb, policy: LinkPolicy.bundled ?? LinkPolicy.empty, auth: auth,
                          notifyQueueDepth: 1)
        hub.attachDevice(LinkFakeDevice())
        let s = hub.openSession(role: .control)
        let release = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
        s.onNotify = { _ in entered.signal(); release.wait() }
        let note = LinkNotification(packet: makeParamChangedPacket(source: 5), origin: 0, receivedAt: Date())
        hub.ingest(note)
        entered.wait()                              // the first frame is being delivered
        for _ in 0..<4 { hub.ingest(note) }         // a one-frame queue drops three
        XCTAssertEqual(try XCTUnwrap(hub.deviceStats().first).notifyDropped, 3)
        s.onNotify = nil
        for _ in 0..<2 { release.signal() }

        hub.detachDevice()
        hub.attachDevice(LinkFakeDevice())
        XCTAssertEqual(try XCTUnwrap(hub.deviceStats().first).notifyDropped, 0, "a fresh attachment")
        hub.detachDevice()
    }

    // MARK: Detach races

    /// A lock taken while the device detaches must never leave `locked_by`
    /// on the offline entry.
    func testLockRacingADetachLeavesNoHolderOffline() {
        let hub = makeHub()
        let s = hub.openSession(role: .control)
        for _ in 0..<200 {
            hub.attachDevice(LinkFakeDevice())
            let handle = hub.currentHandle
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = hub.acquireLock(session: s.id, handle: handle, timeout: 5)
                done.signal()
            }
            hub.detachDevice()
            done.wait()
            XCTAssertNil(hub.registry.device(handle: handle)?.lockedBy, "an offline device names no holder")
        }
    }

    /// A subscribe racing a detach answers no_device, never ok with 0 Hz from
    /// the stopped scheduler.
    func testPollSubscribeRacingADetachIsNeverAZeroGrant() {
        let hub = makeHub()
        let s = hub.openSession(role: .control)
        for _ in 0..<200 {
            hub.attachDevice(LinkFakeDevice())
            let handle = hub.currentHandle
            let result = LinkLockedBox<[(slot: Int, grantedHz: Double)]?>()
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                result.add(hub.subscribePolls(session: s.id, handle: handle,
                                              requests: [(slot: 0, spec: self.levels(handle: handle), hz: 10)]))
                done.signal()
            }
            hub.detachDevice()
            done.wait()
            if let granted = result.all.first ?? nil {
                XCTAssertGreaterThan(granted.first?.grantedHz ?? 0, 0, "ok carries a real grant")
            }
        }
    }

    // MARK: Auth mode (spec 6.1, 7.12)

    /// Spec 7.12: a switch to pairing revokes every token and closes every
    /// network session with 4002, paired ones included; the local UI stays.
    /// The release runs off the calling (main) thread.
    func testRequiringPairingClosesEveryNetworkSession() {
        let hub = makeHub()
        hub.auth.authMode = .none
        let local = hub.openSession(role: .admin, id: LinkHub.localSessionID)
        let open = hub.openSession(role: .admin)
        let pin = hub.auth.beginPairing()
        guard case .success(let paired) = hub.auth.pair(pin: pin, clientName: "Phone", requestedRole: .control,
                                                        from: "192.168.1.5") else { return XCTFail("pair") }
        let client = hub.openSession(role: .admin, clientID: paired.client.id)
        let closed = LinkLockedBox<String>()
        open.onClosedByHub = { closed.add("open") }
        client.onClosedByHub = { closed.add("paired") }
        local.onClosedByHub = { closed.add("local") }
        let released = expectation(description: "released")
        hub.onModeChangeClosed = { released.fulfill() }

        hub.auth.authMode = .pin

        XCTAssertEqual(hub.sessionCount, 1, "they leave the table at once; only the local UI remains")
        XCTAssertTrue(hub.auth.clients.isEmpty, "every token is revoked")
        wait(for: [released], timeout: 3)
        XCTAssertEqual(Set(closed.all), ["open", "paired"], "each network session hears 4002")
        XCTAssertEqual(local.role, .admin)
    }

    /// A session opened under the gate on the old mode is caught by a switch
    /// announced while it was opening (spec 7.12 against a racing hello).
    func testASessionOpenedAsTheModeSwitchesIsStillClosed() {
        let hub = makeHub()
        hub.auth.authMode = .none
        let entered = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        let opened = LinkLockedBox<LinkHubSession>()
        let closed = expectation(description: "closed by the switch")
        DispatchQueue.global().async {
            hub.withAuthModeGate { mode in
                XCTAssertEqual(mode, LinkAuthMode.none)
                entered.signal()
                proceed.wait()                       // the switch is written meanwhile
                let s = hub.openSession(role: .admin)
                s.onClosedByHub = { closed.fulfill() }
                opened.add(s)
            }
        }
        entered.wait()
        let switched = expectation(description: "switched")
        DispatchQueue.global().async { hub.auth.authMode = .pin; switched.fulfill() }
        Thread.sleep(forTimeInterval: 0.1)           // the switch now waits on the gate
        proceed.signal()
        wait(for: [switched, closed], timeout: 3)
        XCTAssertEqual(hub.sessionCount, 0)
        XCTAssertEqual(opened.all.count, 1)
    }

    func testOpenAccessMakesEverySessionAdmin() {
        let hub = makeHub()
        hub.auth.authMode = .pin
        let viewer = hub.openSession(role: .viewer, clientID: 42)
        hub.auth.authMode = .none
        XCTAssertEqual(viewer.role, .admin)
    }
}
