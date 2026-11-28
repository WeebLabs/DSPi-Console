//
//  LinkSessionHandlerTests.swift
//  DSPi ConsoleTests
//
//  The server-side protocol brain, driven with decoded input and asserted on
//  the bytes it emits.  No socket, no NIO.
//

import XCTest
@testable import DSPi_Console

final class LinkSessionHandlerTests: XCTestCase {

    private var tmpAuthURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("lsh-\(UUID().uuidString).json")
    }

    private func makeStack() -> (LinkHub, LinkAuthStore, LinkPolicy) {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: tmpAuthURL)
        auth.authMode = .pin   // pairing is what these tests exercise; a new hub starts open
        let policy = LinkPolicy.bundled ?? LinkPolicy.empty
        let hub = LinkHub(usb: usb, policy: policy, auth: auth)
        return (hub, auth, policy)
    }

    /// Collects everything the handler emits, decoding text as LinkMessage.
    private final class Sink {
        var outbound: [LinkOutbound] = []
        var messages: [LinkMessage] = []
        var binary: [Data] = []
        var closes: [UInt16] = []
        func receive(_ o: LinkOutbound) {
            outbound.append(o)
            switch o {
            case .text(let d): if let m = try? LinkMessage.decode(d) { messages.append(m) }
            case .binary(let d): binary.append(d)
            case .close(let c): closes.append(c)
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
        func hubHello() -> LinkHelloHub? {
            for m in messages { if case .helloHub(let h) = m { return h } }
            return nil
        }
    }

    private func handler(_ hub: LinkHub, _ auth: LinkAuthStore, _ policy: LinkPolicy, _ sink: Sink,
                         peer: String = "192.168.1.5") -> LinkSessionHandler {
        LinkSessionHandler(hub: hub, auth: auth, policy: policy, peer: peer) { sink.receive($0) }
    }

    private func text(_ m: LinkMessage) -> Data { try! m.encoded() }

    // MARK: - Hello

    func testHelloReturnsHubHelloWithCaps() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Phone")))))
        let hello = sink.hubHello()
        XCTAssertNotNil(hello)
        XCTAssertEqual(hello?.hub.kind, .console)
        XCTAssertEqual(hello?.auth, .pin)
        XCTAssertTrue(hello?.caps.contains("cmd") ?? false)
        XCTAssertTrue(hello?.caps.contains("notify") ?? false)
    }

    func testMalformedJSONCloses() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(Data("{not json".utf8))
        XCTAssertEqual(sink.closes, [4000])
    }

    // MARK: - Auth gating

    func testCommandBeforeAuthIsRejected() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.deviceList(LinkDeviceListRequest(id: 1))))
        XCTAssertEqual(sink.lastErr()?.code, "unauthenticated")
    }

    func testBinaryBeforeAuthIsDropped() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        let req = LinkCmdRequest(tag: 1, handle: 0, direction: .get, bRequest: 0x50,
                                 wValue: 9, wIndex: 2, wLength: 4)
        h.receiveBinary(LinkFrame.cmdRequest(req).encode())
        XCTAssertTrue(sink.binary.isEmpty, "no data-plane traffic before auth")
    }

    // MARK: - Pairing

    func testPairWithCorrectPINOpensSession() {
        let (hub, auth, policy) = makeStack()
        let pin = auth.beginPairing()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Phone")))))
        h.receiveText(text(.authPair(LinkAuthPair(id: 1, pin: pin, name: "Phone", role: .control))))
        let ok = sink.lastOk()
        XCTAssertNotNil(ok)
        let body = try? ok?.decodeBody(LinkAuthOkBody.self)
        XCTAssertEqual(body?.role, .control)
        XCTAssertNotNil(body?.token, "pairing returns a token")
        XCTAssertTrue(h.isAuthenticated)
    }

    func testPairWithWrongPINFails() {
        let (hub, auth, policy) = makeStack()
        _ = auth.beginPairing()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.authPair(LinkAuthPair(id: 1, pin: "000000", name: "Phone", role: .control))))
        XCTAssertEqual(sink.lastErr()?.code, "unauthenticated")
        XCTAssertFalse(h.isAuthenticated)
    }

    func testTokenReauthenticates() {
        let (hub, auth, policy) = makeStack()
        let pin = auth.beginPairing()
        guard case .success(let result) = auth.pair(pin: pin, clientName: "Phone",
                                                    requestedRole: .control, from: "192.168.1.5") else {
            return XCTFail("pair failed")
        }
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.authToken(LinkAuthToken(id: 1, token: result.token))))
        XCTAssertTrue(h.isAuthenticated)
        let body = try? sink.lastOk()?.decodeBody(LinkAuthOkBody.self)
        XCTAssertEqual(body?.role, .control)
    }

    // MARK: - Policy denial list in the ok

    func testViewerAuthOkListsDeniedControlCommands() {
        let (hub, auth, policy) = makeStack()
        let pin = auth.beginPairing()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.authPair(LinkAuthPair(id: 1, pin: pin, name: "TV", role: .viewer))))
        let body = try? sink.lastOk()?.decodeBody(LinkAuthOkBody.self)
        // ROUTE.MASTER_VOLUME's SET must be in a viewer's denied_ids (dir 0 = SET);
        // the 1.2 denied field goes out empty.
        let deniedIDs = body?.policy?.deniedIDs ?? []
        XCTAssertTrue(deniedIDs.contains([Int(VC.ROUTE.MASTER_VOLUME.id), 0]), "viewer is denied master volume")
        XCTAssertEqual(body?.policy?.denied, [])
    }

    // MARK: - Device list and rename

    private func authedAdmin(_ hub: LinkHub, _ auth: LinkAuthStore, _ policy: LinkPolicy, _ sink: Sink) -> LinkSessionHandler {
        auth.authMode = LinkAuthMode.none    // every session is admin
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Admin")))))
        h.receiveText(text(.authPair(LinkAuthPair(id: 1, pin: "000000", name: "Admin", role: .admin))))
        return h
    }

    func testDeviceListReflectsRegistry() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        hub.registry.deviceOnline(HubDeviceInfo(serial: "SER123", platform: 1, firmware: "1.1.7",
                                                outputs: 9, inputs: 8, wireVersion: 30, link: .usb))
        h.receiveText(text(.deviceList(LinkDeviceListRequest(id: 2))))
        let body = try? sink.lastOk()?.decodeBody(LinkDeviceListBody.self)
        XCTAssertEqual(body?.devices.first?.serial, "SER123")
    }

    func testDeviceAddedEventPushedToSession() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        withExtendedLifetime(h) {
            hub.registry.deviceOnline(HubDeviceInfo(serial: "SER999", platform: 1, firmware: "1.1.7",
                                                    outputs: 9, inputs: 8, wireVersion: 30, link: .usb))
            let added = sink.messages.contains { if case .deviceAdded = $0 { return true }; return false }
            XCTAssertTrue(added, "a device coming online reaches the session as device.added")
        }
    }

    // MARK: - Snapshot

    func testSnapshotMissesWithoutCache() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        h.receiveText(text(.deviceSnapshot(LinkDeviceSnapshotRequest(id: 3, handle: 0))))
        // No id on this request, so the error carries a nil id; just assert one was sent.
        XCTAssertEqual(sink.lastErr()?.code, "no_device")
    }

    // MARK: - Unknown type

    func testUnknownTypeAfterAuthAnswersUnknownType() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        // fwProgress is an event, not a request the hub expects inbound.
        h.receiveText(text(.unknown(type: "made.up", id: 7)))
        XCTAssertEqual(sink.lastErr()?.code, "unknown_type")
        XCTAssertEqual(sink.lastErr()?.id, 7)
    }

    // MARK: - Locks over two handlers on one hub

    /// Spec 7.7: with no device there is nothing to lock, which is no_device,
    /// not `locked`; nor is a handle other than the attached device's.
    func testLockWithoutThatDeviceIsNoDevice() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        h.receiveText(text(.lockAcquire(LinkLockAcquire(id: 5, handle: 0, reason: "x", timeoutMs: 5000))))
        XCTAssertEqual(sink.lastErr()?.code, "no_device")
        XCTAssertEqual(sink.lastErr()?.id, 5)

        hub.attachDevice(LinkFakeDevice())
        h.receiveText(text(.lockAcquire(LinkLockAcquire(id: 6, handle: 9, reason: "x", timeoutMs: 5000))))
        XCTAssertEqual(sink.lastErr()?.code, "no_device")
        XCTAssertEqual(sink.lastErr()?.id, 6)
        h.receiveText(text(.lockRelease(LinkLockRelease(id: 7, handle: 9))))
        XCTAssertEqual(sink.lastErr()?.code, "no_device")
        XCTAssertEqual(sink.lastErr()?.id, 7)
        h.receiveText(text(.lockAcquire(LinkLockAcquire(id: 8, handle: Int(hub.currentHandle),
                                                        reason: "x", timeoutMs: 5000))))
        XCTAssertEqual(sink.lastOk()?.id, 8)
        hub.detachDevice()
    }

    // MARK: - Review round 2

    /// P2: a second login on one connection must not leak the first session.
    func testSecondAuthenticationClosesTheFirstSession() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        let pin1 = auth.beginPairing()
        h.receiveText(text(.authPair(LinkAuthPair(id: 1, pin: pin1, name: "A", role: .control))))
        XCTAssertEqual(hub.sessionCount, 1)
        let pin2 = auth.beginPairing()
        h.receiveText(text(.authPair(LinkAuthPair(id: 2, pin: pin2, name: "A again", role: .control))))
        XCTAssertEqual(hub.sessionCount, 1, "the first session is closed, not orphaned")
        XCTAssertTrue(h.isAuthenticated)
    }

    /// P2: with auth "none" the session opens on hello and no auth message is
    /// needed, as the spec says.
    func testOpenAccessOpensASessionOnHello() {
        let (hub, auth, policy) = makeStack()
        auth.authMode = LinkAuthMode.none
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Kiosk")))))
        XCTAssertTrue(h.isAuthenticated, "no auth step in open access")
        h.receiveText(text(.deviceList(LinkDeviceListRequest(id: 5))))
        XCTAssertNotNil(sink.lastOk(), "requests work straight after hello")
        XCTAssertNil(sink.lastErr())
    }

    /// P1: revoking a connected client closes its socket with 4002 at once.
    func testRevokedClientIsClosedWith4002() {
        let (hub, auth, policy) = makeStack()
        let pin = auth.beginPairing()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.authPair(LinkAuthPair(id: 1, pin: pin, name: "Phone", role: .admin))))
        XCTAssertTrue(h.isAuthenticated)
        let cid = try! XCTUnwrap(auth.clients.first?.id)

        auth.revoke(cid: cid)

        XCTAssertEqual(sink.closes, [4002])
        XCTAssertFalse(h.isAuthenticated)
        h.receiveText(text(.deviceList(LinkDeviceListRequest(id: 9))))
        XCTAssertEqual(sink.lastErr()?.code, "unauthenticated", "nothing routes after revocation")
    }

    // MARK: - Review round 3

    /// A revocation arrives on the main actor while the connection's loop
    /// may be reading `session`; the handler's state changes on its loop only.
    func testRevocationFromAnotherThreadChangesStateOnTheLoop() throws {
        let (hub, auth, policy) = makeStack()
        hub.attachDevice(LinkFakeDevice())
        let sink = Sink()
        let loopLock = NSLock()
        var loop: [() -> Void] = []   // the fake event loop; this thread drains it
        let h = LinkSessionHandler(hub: hub, auth: auth, policy: policy, peer: "192.168.1.5",
                                   perform: { block in loopLock.lock(); loop.append(block); loopLock.unlock() },
                                   emit: { sink.receive($0) })
        let pin = auth.beginPairing()
        h.receiveText(text(.authPair(LinkAuthPair(id: 1, pin: pin, name: "Phone", role: .admin))))
        XCTAssertTrue(h.isAuthenticated)
        let cid = try XCTUnwrap(auth.clients.first?.id)

        let revoked = expectation(description: "revoked off the loop")
        DispatchQueue.global().async { auth.revoke(cid: cid); revoked.fulfill() }
        wait(for: [revoked], timeout: 2)
        XCTAssertTrue(h.isAuthenticated, "nothing off the loop touches handler state")
        XCTAssertTrue(sink.closes.isEmpty)

        // A CMD read before the hop runs meets a hub session that is gone.
        let cmd = LinkFrame.cmdRequest(LinkCmdRequest(tag: 9, handle: hub.currentHandle, direction: .set,
                                                      bRequest: 0xD2, wIndex: 2,
                                                      payload: Data([0, 0, 0, 0]))).encode()
        h.receiveBinary(cmd)
        guard case .cmdResponse(let refused)? = sink.binary.last.flatMap({ try? LinkFrame.decode($0) }) else {
            return XCTFail("expected a CMD response")
        }
        XCTAssertEqual(refused.tag, 9)
        XCTAssertEqual(refused.status, .noDevice, "a revoked session's command is not routed")

        loopLock.lock(); let blocks = loop; loop.removeAll(); loopLock.unlock()
        XCTAssertEqual(blocks.count, 1, "the close was handed to the loop")
        blocks.forEach { $0() }
        XCTAssertFalse(h.isAuthenticated)
        XCTAssertEqual(sink.closes, [4002])

        let before = sink.binary.count
        h.receiveBinary(cmd)
        XCTAssertEqual(sink.binary.count, before, "after the close nothing routes")
    }

    // MARK: - Lock timeout and role

    private func lockAcquire(_ h: LinkSessionHandler, id: Int, timeoutMs: Int?) {
        h.receiveText(text(.lockAcquire(LinkLockAcquire(id: id, handle: 0, reason: "x", timeoutMs: timeoutMs))))
    }

    /// The local UI is not exempt from locks, so a client must not be able
    /// to hold one for days: the timeout is capped and the cap reported.
    func testLockTimeoutIsCappedAndReported() throws {
        let (hub, auth, policy) = makeStack()
        hub.attachDevice(LinkFakeDevice())
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        lockAcquire(h, id: 5, timeoutMs: 3_600_000)
        let ok = try XCTUnwrap(sink.lastOk())
        XCTAssertEqual(ok.id, 5)
        XCTAssertEqual(ok.body["timeout_ms"], .number(60_000), "an hour is cut to 60 s")
        h.receiveText(text(.lockRelease(LinkLockRelease(id: 6, handle: 0))))

        lockAcquire(h, id: 7, timeoutMs: nil)
        XCTAssertEqual(sink.lastOk()?.body["timeout_ms"], .number(10_000), "the default is granted as is")
    }

    func testNegativeLockTimeoutIsRejected() {
        let (hub, auth, policy) = makeStack()
        hub.attachDevice(LinkFakeDevice())
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        lockAcquire(h, id: 5, timeoutMs: -1)
        XCTAssertEqual(sink.lastErr()?.code, "bad_request")
        XCTAssertEqual(sink.lastErr()?.id, 5)
        XCTAssertNil(sink.lastOk().flatMap { $0.id == 5 ? $0 : nil })
    }

    func testViewerCannotTakeTheLock() {
        let (hub, auth, policy) = makeStack()
        hub.attachDevice(LinkFakeDevice())
        let pin = auth.beginPairing()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.authPair(LinkAuthPair(id: 1, pin: pin, name: "TV", role: .viewer))))
        XCTAssertTrue(h.isAuthenticated)
        lockAcquire(h, id: 5, timeoutMs: 5000)
        XCTAssertEqual(sink.lastErr()?.code, "denied")
        XCTAssertEqual(sink.lastErr()?.id, 5)
    }

    // MARK: - Unknown and unsupported binary frames

    private func lastFrame(_ sink: Sink) -> LinkFrame? {
        sink.binary.last.flatMap { try? LinkFrame.decode($0) }
    }

    /// Spec 8: an unknown request type is answered UNSUPPORTED with its tag.
    func testUnknownRequestFrameTypeAnswersUnsupportedWithItsTag() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        h.receiveBinary(Data([0x06, 0x00, 0x34, 0x12, 0xAA, 0xBB]))
        XCTAssertEqual(lastFrame(sink), .cmdResponse(LinkCmdResponse(tag: 0x1234, status: .unsupported)))
    }

    /// Types from 0x80 are hub-to-client; a client sending one is not asking
    /// for anything, and garbage that does not decode is dropped (spec 10.4).
    func testUnknownResponseTypeAndGarbageAreDropped() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        h.receiveBinary(Data([0x90, 0x00, 0x01, 0x00]))
        h.receiveBinary(Data([0x01]))                        // truncated CMD
        h.receiveBinary(Data([0x06, 0x00]))                  // unknown, tag unreadable
        XCTAssertTrue(sink.binary.isEmpty)
    }

    /// No firmware transfer can be open, so a chunk is refused, not ignored.
    func testFwDataChunkIsRefused() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        h.receiveBinary(LinkFrame.fwData(LinkFwDataFrame(tag: 3, offset: 4096, data: Data([1, 2, 3]))).encode())
        XCTAssertEqual(lastFrame(sink), .fwDataAck(LinkFwDataAck(tag: 3, offset: 4096, status: .unsupported)))
    }

    // MARK: - BAD_FRAME (spec 8.1)

    /// A CMD whose header carries a tag but whose body does not decode is
    /// answered BAD_FRAME under that tag, not dropped.
    func testMalformedCommandAnswersBadFrameWithItsTag() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        h.receiveBinary(Data([0x01, 0x00, 0x34, 0x12, 0x00]))                    // truncated body
        XCTAssertEqual(lastFrame(sink), .cmdResponse(LinkCmdResponse(tag: 0x1234, status: .badFrame)))
        h.receiveBinary(Data([0x01, 0x00, 0x35, 0x12, 0x00, 0x07, 0x10, 0x00,   // direction 7
                              0x00, 0x00, 0x02, 0x09, 0x04, 0x00]))
        XCTAssertEqual(lastFrame(sink), .cmdResponse(LinkCmdResponse(tag: 0x1235, status: .badFrame)))
    }

    // MARK: - Reply order (spec 8.2)

    /// A handler whose output is safe to read while router queues write it.
    private func lockedHandler(_ hub: LinkHub, _ auth: LinkAuthStore,
                               _ policy: LinkPolicy) -> (LinkSessionHandler, LinkLockedBox<LinkOutbound>) {
        let out = LinkLockedBox<LinkOutbound>()
        let h = LinkSessionHandler(hub: hub, auth: auth, policy: policy, peer: "192.168.1.5") { out.add($0) }
        return (h, out)
    }

    private func responses(_ out: LinkLockedBox<LinkOutbound>) -> [LinkCmdResponse] {
        out.all.compactMap {
            guard case .binary(let d) = $0, case .cmdResponse(let r)? = try? LinkFrame.decode(d) else { return nil }
            return r
        }
    }

    private func messages(_ out: LinkLockedBox<LinkOutbound>) -> [LinkMessage] {
        out.all.compactMap { if case .text(let d) = $0 { return try? LinkMessage.decode(d) }; return nil }
    }

    /// A device whose meter read waits on `gate`, so a command can be held in
    /// the router while others arrive behind it.
    private func gatedDevice(_ gate: DispatchSemaphore) -> LinkFakeDevice {
        let device = LinkFakeDevice()
        device.responder = { req in
            if req.commandID == VC.MEAS.LEVELS.id { gate.wait() }
            return LinkCmdResponse(tag: req.tag, status: .ok,
                                   payload: req.direction == .get ? Data([1]) : Data())
        }
        return device
    }

    private func levelsRequest(tag: UInt16, handle: UInt8, wLength: UInt16 = 41) -> Data {
        LinkFrame.cmdRequest(LinkCmdRequest(tag: tag, handle: handle, direction: .get,
                                            bRequest: VC.MEAS.LEVELS.number, wValue: 0,
                                            wIndex: VC.MEAS.LEVELS.usbIndex, wLength: wLength)).encode()
    }

    /// Refusals decided at once (TOO_LARGE, NO_DEVICE, BAD_FRAME, the router's
    /// own) wait for the session's earlier command still at the device.
    func testRejectionsDoNotOvertakeAnEarlierQueuedCommand() {
        let (hub, auth, policy) = makeStack()
        let gate = DispatchSemaphore(value: 0)
        hub.attachDevice(gatedDevice(gate))
        auth.authMode = LinkAuthMode.none
        let (h, out) = lockedHandler(hub, auth, policy)
        h.receiveText(text(.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Order")))))
        let handle = hub.currentHandle

        h.receiveBinary(levelsRequest(tag: 1, handle: handle))                   // held at the device
        h.receiveBinary(levelsRequest(tag: 2, handle: handle, wLength: 9000))    // TOO_LARGE
        h.receiveBinary(levelsRequest(tag: 3, handle: 9))                        // NO_DEVICE
        h.receiveBinary(Data([0x01, 0x00, 0x04, 0x00, 0x00]))                   // BAD_FRAME
        let other = hub.openSession(role: .control)
        XCTAssertEqual(hub.acquireLock(session: other.id, handle: handle, timeout: 5), .ok)
        h.receiveBinary(levelsRequest(tag: 5, handle: handle))                   // the router's LOCKED

        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertTrue(responses(out).isEmpty, "nothing overtakes the read still at the device")
        gate.signal()
        XCTAssertTrue(linkWaitUntil(3) { responses(out).count == 5 })
        XCTAssertEqual(responses(out).map { $0.tag }, [1, 2, 3, 4, 5])
        XCTAssertEqual(responses(out).map { $0.status }, [.ok, .tooLarge, .noDevice, .badFrame, .locked])
        hub.closeSession(other.id)
        hub.detachDevice()
    }

    /// Spec 5: a client that keeps sending while its earlier commands are
    /// unanswered is closed with 1013 once the hub has held too many replies.
    func testClientThatOutrunsTheHubIsClosedWith1013() {
        let (hub, auth, policy) = makeStack()
        let gate = DispatchSemaphore(value: 0)
        hub.attachDevice(gatedDevice(gate))
        auth.authMode = LinkAuthMode.none
        let (h, out) = lockedHandler(hub, auth, policy)
        h.receiveText(text(.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Flood")))))
        let handle = hub.currentHandle

        for tag in 0..<UInt16(LinkSessionHandler.maxHeldReplies + 20) {
            h.receiveBinary(levelsRequest(tag: tag, handle: handle))
        }
        let closes = out.all.compactMap { o -> UInt16? in if case .close(let c) = o { return c }; return nil }
        XCTAssertEqual(closes, [1013], "closed once, with 1013")
        XCTAssertTrue(responses(out).isEmpty, "the held replies wait for the first")
        for _ in 0..<16 { gate.signal() }
        hub.detachDevice()
    }

    // MARK: - poll.subscribe (spec 7.6)

    private func pollSubscribe(_ h: LinkSessionHandler, id: Int, handle: Int, len: Int = 41) {
        let spec = LinkPollSpec(slot: 0, req: Int(VC.MEAS.LEVELS.number), val: 0,
                                idx: Int(VC.MEAS.LEVELS.usbIndex), len: len, hz: 10)
        h.receiveText(text(.pollSubscribe(LinkPollSubscribe(id: id, handle: handle, polls: [spec]))))
    }

    func testPollSubscribeChecksLengthAndHandle() {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)

        pollSubscribe(h, id: 2, handle: 0)
        XCTAssertEqual(sink.lastErr()?.code, "no_device", "no device attached")
        XCTAssertEqual(sink.lastErr()?.id, 2)

        hub.attachDevice(LinkFakeDevice())
        pollSubscribe(h, id: 3, handle: Int(hub.currentHandle), len: 0)
        XCTAssertEqual(sink.lastErr()?.code, "bad_request", "a zero-length GET is refused")
        XCTAssertEqual(sink.lastErr()?.id, 3)
        pollSubscribe(h, id: 4, handle: 9)
        XCTAssertEqual(sink.lastErr()?.code, "no_device", "another handle")
        XCTAssertEqual(sink.lastErr()?.id, 4)
        pollSubscribe(h, id: 5, handle: Int(hub.currentHandle))
        let body = try? sink.lastOk()?.decodeBody(LinkPollSubscribeBody.self)
        XCTAssertEqual(sink.lastOk()?.id, 5)
        XCTAssertEqual(body?.granted.first?.hz, 10)
        h.connectionClosed()
        hub.detachDevice()
    }

    // MARK: - Snapshot (spec 7.5)

    func testSnapshotChecksTheHandleAndReadsAColdCache() throws {
        let (hub, auth, policy) = makeStack()
        hub.snapshotRetryDelays = []
        var blob = Data(count: Int(BULK_PARAMS_SIZE)); blob[0] = UInt8(WIRE_FORMAT_VERSION)
        let device = LinkFakeDevice()
        let reads = LinkLockedBox<Int>()
        device.responder = { [blob] req in
            guard req.commandID == VC.STORE.ALL_PARAMS.id else { return LinkCmdResponse(tag: req.tag, status: .ok) }
            reads.add(1)
            return reads.all.count == 1 ? LinkCmdResponse(tag: req.tag, status: .vcBusy)
                                        : LinkCmdResponse(tag: req.tag, status: .ok, payload: blob)
        }
        hub.attachDevice(device)
        XCTAssertTrue(linkWaitUntil(2) { reads.all.count == 1 }, "the warm read failed")
        auth.authMode = LinkAuthMode.none
        let (h, out) = lockedHandler(hub, auth, policy)
        h.receiveText(text(.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Snap")))))

        h.receiveText(text(.deviceSnapshot(LinkDeviceSnapshotRequest(id: 3, handle: 9))))
        XCTAssertTrue(linkWaitUntil(2) { self.messages(out).contains { if case .err(let e) = $0 { return e.id == 3 }; return false } })
        guard case .err(let wrong)? = messages(out).last else { return XCTFail("expected an err") }
        XCTAssertEqual(wrong.code, "no_device")

        h.receiveText(text(.deviceSnapshot(LinkDeviceSnapshotRequest(id: 4, handle: Int(hub.currentHandle)))))
        XCTAssertTrue(linkWaitUntil(3) { self.messages(out).contains { if case .ok(let ok) = $0 { return ok.id == 4 }; return false } },
                      "a cold cache is read, not answered no_device")
        guard case .ok(let ok)? = messages(out).last else { return XCTFail("expected an ok") }
        let body = try ok.decodeBody(LinkSnapshotBody.self)
        XCTAssertEqual(body.handle, Int(hub.currentHandle))
        XCTAssertEqual(body.wireVersion, WIRE_FORMAT_VERSION)
        hub.detachDevice()
    }

    // MARK: - hub.stats and auth.list (spec 7.3, 7.9)

    func testHubStatsReportsSessionsUptimeAndDevices() throws {
        let (hub, auth, policy) = makeStack()
        hub.attachDevice(LinkFakeDevice())
        let local = hub.openSession(role: .admin, id: LinkHub.localSessionID)
        let sink = Sink()
        let h = authedAdmin(hub, auth, policy, sink)
        h.receiveText(text(.hubStats(LinkHubStatsRequest(id: 9))))
        let body = try XCTUnwrap(sink.lastOk()?.decodeBody(LinkHubStatsBody.self))
        XCTAssertEqual(body.sessions, 1, "network sessions only; the local UI is not one")
        withExtendedLifetime(local) {}
        XCTAssertNotNil(body.uptimeS)
        XCTAssertEqual(body.devices?.map { $0.handle }, [Int(hub.currentHandle)])
        XCTAssertNotNil(body.devices?.first?.cmds)
        hub.detachDevice()
    }

    func testAuthListReportsWhichClientsAreOnline() throws {
        let (hub, auth, policy) = makeStack()
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        let pin = auth.beginPairing()
        h.receiveText(text(.authPair(LinkAuthPair(id: 1, pin: pin, name: "Admin", role: .admin))))
        let connected = try XCTUnwrap(auth.clients.first?.id)
        let pin2 = auth.beginPairing()
        guard case .success(let away) = auth.pair(pin: pin2, clientName: "Away", requestedRole: .viewer,
                                                  from: "192.168.1.6") else { return XCTFail("pair") }

        h.receiveText(text(.authList(LinkAuthList(id: 2))))
        let body = try XCTUnwrap(sink.lastOk()?.decodeBody(LinkAuthListBody.self))
        let online = Dictionary(uniqueKeysWithValues: body.clients.map { ($0.cid, $0.online) })
        XCTAssertEqual(online[connected], true)
        XCTAssertEqual(online[away.client.id], false)
    }

    // MARK: - Re-authentication (spec 6.1)

    /// Open access: a token or a courtesy auth.pair answers with the session
    /// opened at hello, still admin, its lock intact; a paired client's
    /// stored role does not demote it.
    func testOpenAccessReauthKeepsTheSessionAdminAndItsLock() throws {
        let (hub, auth, policy) = makeStack()
        hub.attachDevice(LinkFakeDevice())
        let pin = auth.beginPairing()
        guard case .success(let paired) = auth.pair(pin: pin, clientName: "TV", requestedRole: .viewer,
                                                    from: "192.168.1.5") else { return XCTFail("pair") }
        auth.authMode = LinkAuthMode.none
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.helloClient(LinkHelloClient(client: LinkClientInfo(name: "TV")))))
        lockAcquire(h, id: 2, timeoutMs: 5000)
        XCTAssertEqual(sink.lastOk()?.id, 2)
        let holder = try XCTUnwrap(hub.registry.device(handle: hub.currentHandle)?.lockedBy)

        h.receiveText(text(.authToken(LinkAuthToken(id: 3, token: paired.token))))
        let tokenOk = try XCTUnwrap(sink.lastOk()?.decodeBody(LinkAuthOkBody.self))
        XCTAssertEqual(tokenOk.session, Int(holder))
        XCTAssertEqual(tokenOk.role, .admin, "a token never demotes an open-access session")

        h.receiveText(text(.authPair(LinkAuthPair(id: 4, pin: "000000", name: "TV", role: .viewer))))
        let pairOk = try XCTUnwrap(sink.lastOk()?.decodeBody(LinkAuthOkBody.self))
        XCTAssertEqual(pairOk.session, Int(holder))
        XCTAssertEqual(pairOk.role, .admin)

        XCTAssertEqual(hub.sessionCount, 1)
        XCTAssertEqual(hub.registry.device(handle: hub.currentHandle)?.lockedBy, holder, "the lock survives")
        hub.detachDevice()
    }

    /// The same paired client authenticating again keeps its session.
    func testSameClientTokenKeepsItsSession() throws {
        let (hub, auth, policy) = makeStack()
        hub.attachDevice(LinkFakeDevice())
        let pin = auth.beginPairing()
        guard case .success(let paired) = auth.pair(pin: pin, clientName: "Phone", requestedRole: .control,
                                                    from: "192.168.1.5") else { return XCTFail("pair") }
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.authToken(LinkAuthToken(id: 1, token: paired.token))))
        let first = try XCTUnwrap(sink.lastOk()?.decodeBody(LinkAuthOkBody.self))
        lockAcquire(h, id: 2, timeoutMs: 5000)
        XCTAssertEqual(sink.lastOk()?.id, 2)

        h.receiveText(text(.authToken(LinkAuthToken(id: 3, token: paired.token))))
        let again = try XCTUnwrap(sink.lastOk()?.decodeBody(LinkAuthOkBody.self))
        XCTAssertEqual(again.session, first.session)
        XCTAssertEqual(hub.sessionCount, 1)
        XCTAssertEqual(hub.registry.device(handle: hub.currentHandle)?.lockedBy.map { Int($0) }, first.session)
        hub.detachDevice()
    }

    // MARK: - Auth mode switch (spec 7.12)

    func testRequiringPairingClosesAnOpenAccessConnectionWith4002() {
        let (hub, auth, policy) = makeStack()
        auth.authMode = LinkAuthMode.none
        let sink = Sink()
        let h = handler(hub, auth, policy, sink)
        h.receiveText(text(.helloClient(LinkHelloClient(client: LinkClientInfo(name: "Kiosk")))))
        XCTAssertTrue(h.isAuthenticated)
        let released = expectation(description: "released")
        hub.onModeChangeClosed = { released.fulfill() }
        auth.authMode = .pin
        wait(for: [released], timeout: 3)
        XCTAssertEqual(sink.closes, [4002])
        XCTAssertFalse(h.isAuthenticated)
        XCTAssertEqual(hub.sessionCount, 0)
    }
}
