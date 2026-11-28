//
//  NetworkTransportTests.swift
//  DSPi ConsoleTests
//

import XCTest
import Combine
@testable import DSPi_Console

final class NetworkTransportTests: XCTestCase {

    private func make() -> (NetworkTransport, LinkClientFake, LinkTokenStore) {
        let client = LinkClientFake()
        let tokens = LinkTokenStore(service: "test-\(UUID().uuidString)")
        let t = NetworkTransport(client: client, hubID: "hub-1", hubName: "Studio",
                                 tokens: tokens, clientName: "Tester")
        return (t, client, tokens)
    }

    private func info(_ serial: String, handle: Int, state: LinkDeviceState = .online) -> LinkDeviceInfo {
        LinkDeviceInfo(handle: handle, serial: serial, name: "Living room", state: state,
                       protocolVersion: LinkDeviceProtocol(major: 1, minor: 0))
    }

    /// A board whose device object carries no protocol (legacy firmware, or a
    /// hub older than spec 1.3 that does not say) gets no paged request: it
    /// would run an unrelated 1.1.6 opcode.
    func testABoardWithoutProtocolGetsNoPagedRequest() {
        let (t, client, _) = make()
        client.responder = { LinkCmdResponse(tag: $0.tag, status: .ok, payload: Data(count: Int($0.wLength))) }
        t.bind(serial: "OLD1")
        client.setDevices([LinkDeviceInfo(handle: 0, serial: "OLD1", name: "Old", state: .online)])
        client.setState(.ready)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(t.deviceProtocol, .unknown)
        let e = expectation(description: "get")
        DispatchQueue.global().async {
            XCTAssertEqual(t.get(VC.MEAS.LEVELS, length: 21), .failure(.unsupported))
            e.fulfill()
        }
        wait(for: [e], timeout: 3)
        XCTAssertTrue(client.commands.isEmpty, "nothing reached the hub")

        client.setDevices([LinkDeviceInfo(handle: 0, serial: "OLD1", name: "Old", state: .online,
                                          protocolVersion: LinkDeviceProtocol(major: 1, minor: 0))])
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(t.deviceProtocol, .paged(major: 1, minor: 0))
    }

    func testBindResolvesHandleWhenDevicesArrive() {
        let (t, client, _) = make()
        t.bind(serial: "AAAA")
        XCTAssertEqual(t.selectedDevice?.serial, "AAAA", "selected from the moment it is chosen")
        XCTAssertEqual(t.selectedDevice?.hub?.handle, 255, "handle unknown until the list arrives")
        client.setDevices([info("AAAA", handle: 3)])
        XCTAssertEqual(t.selectedDevice?.hub?.handle, 3)
        XCTAssertEqual(t.selectedDevice?.displayName, "Living room via Studio")
    }

    /// While the hub is unreachable the client's inventory is empty (every
    /// connect attempt clears it).  The bound device stays selected, under
    /// the name the hub last gave it, so the picker does not jump to whatever
    /// device happens to be listed first.
    func testBoundDeviceStaysSelectedWhileTheInventoryIsEmpty() {
        let (t, client, _) = make()
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 3)])
        client.setState(.ready)
        XCTAssertTrue(t.isConnected)

        client.setState(.failed("connection lost"))
        client.setDevices([])
        XCTAssertFalse(t.isConnected)
        XCTAssertEqual(t.selectedDevice?.serial, "AAAA")
        XCTAssertEqual(t.selectedDevice?.hub?.handle, 255)
        XCTAssertEqual(t.selectedDevice?.displayName, "Living room via Studio")

        t.bind(serial: "BBBB")
        XCTAssertEqual(t.selectedDevice?.displayName, "DSPi (BBBB) via Studio", "no name borrowed from the last device")
    }

    /// A session that is up is never dropped for an address change: a
    /// dual-stack hub resolves to a different family from one probe to the
    /// next.  The new address is kept and used once the session fails.
    func testHubSeenKeepsAReadySessionAndRemembersTheNewAddress() {
        let (t, client, _) = make()
        let a = URL(string: "ws://10.0.0.2:11915/dspi/v1")!
        let b = URL(string: "ws://[fe80::1%25en0]:11915/dspi/v1")!
        t.connect(to: a)
        client.setState(.ready)
        t.hubSeen(at: b, reappeared: false)
        XCTAssertEqual(client.connectCalls.count, 1, "a healthy socket is left alone")
        XCTAssertEqual(t.url, b)

        client.setState(.failed("connection lost"))
        let redialled = expectation(description: "reconnect")
        redialled.assertForOverFulfill = false
        let probe = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            if client.connectCalls.count >= 2 { redialled.fulfill() }
        }
        wait(for: [redialled], timeout: 3)
        probe.invalidate()
        XCTAssertEqual(client.connectCalls.last?.0, b, "the reconnect goes to the address last seen")
    }

    /// With the session down, a new address is dialled at once, and the hub
    /// coming back during a backoff wait is dialled at once; the same address
    /// re-listed with no news is not, so browse traffic cannot collapse the
    /// backoff ladder for a hub that keeps refusing.
    func testHubSeenDialsADownSessionOnNewsOnly() {
        let (t, client, _) = make()
        let a = URL(string: "ws://10.0.0.2:11915/dspi/v1")!
        let b = URL(string: "ws://10.0.0.7:11915/dspi/v1")!
        t.connect(to: a)
        var failed = 0
        t.onConnectionFailed = { failed += 1 }
        client.setState(.failed("connection lost"))
        XCTAssertEqual(failed, 1)
        XCTAssertTrue(t.isSessionDown)

        t.hubSeen(at: a, reappeared: false)
        XCTAssertEqual(client.connectCalls.count, 1, "same hub, same address, still listed: wait out the backoff")

        t.hubSeen(at: a, reappeared: true)
        XCTAssertEqual(client.connectCalls.count, 2, "back after an absence: dial now")

        client.setState(.failed("connection lost"))
        t.hubSeen(at: b, reappeared: false)
        XCTAssertEqual(client.connectCalls.count, 3, "a new address: dial now")
        XCTAssertEqual(client.connectCalls.last?.0, b)

        client.setState(.connecting)
        XCTAssertFalse(t.isSessionDown, "connecting counts as up")
    }

    func testConnectedRequiresReadyAndOnlineDevice() {
        let (t, client, _) = make()
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 0)])
        XCTAssertFalse(t.isConnected, "not ready yet")
        client.setState(.ready)
        XCTAssertTrue(t.isConnected)
        client.setDevices([info("AAAA", handle: 0, state: .offline)])
        XCTAssertFalse(t.isConnected, "an offline device is not connected")
    }

    func testCommandsCarryTheBoundHandle() {
        let (t, client, _) = make()
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 5)])
        client.setState(.ready)
        let e = expectation(description: "get")
        DispatchQueue.global().async {
            let r = t.getControlRequest(request: 0x50, value: 9, index: 2, length: 4)
            XCTAssertEqual(r, Data([1, 2, 3, 4]))
            e.fulfill()
        }
        wait(for: [e], timeout: 3)
        t.sendControlRequest(request: 0xD2, value: 0, index: 2, data: Data([0, 0, 0, 0]))
        XCTAssertEqual(client.commands.map { $0.handle }, [5, 5])
        XCTAssertEqual(client.commands.last?.direction, .set)
    }

    func testNotificationsFilteredByHandleAndCarryOrigin() {
        let (t, client, _) = make()
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 2)])
        var seen: [LinkNotification] = []
        let token = t.addNotificationObserver { seen.append($0) }
        client.onNotify?(LinkNotifyFrame(tag: 1, handle: 9, origin: 4, packet: makeParamChangedPacket(source: 1)))
        client.onNotify?(LinkNotifyFrame(tag: 2, handle: 2, origin: 4, packet: makeParamChangedPacket(source: 1)))
        XCTAssertEqual(seen.count, 1, "another handle's traffic is ignored")
        XCTAssertEqual(seen.first?.origin, 4)
        token.cancel()
    }

    func testResyncBecomesBulkInvalidated() {
        let (t, client, _) = make()
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 0)])
        var seen: LinkNotification?
        let token = t.addNotificationObserver { seen = $0 }
        client.onResync?(LinkResyncFrame(handle: 0, reason: 0))
        XCTAssertEqual(seen?.eventID, 0x03)
        token.cancel()
    }

    func testBulkReadUsesSnapshotWhenOffered() {
        let (t, client, _) = make()
        client.capabilities.append("snapshot")
        var blob = Data(count: Int(BULK_PARAMS_SIZE)); blob[0] = UInt8(WIRE_FORMAT_VERSION)
        client.snapshotBody = LinkSnapshotBody(handle: 0, wireVersion: WIRE_FORMAT_VERSION, ageMs: 5,
                                               bulkB64: blob.base64EncodedString(), statusB64: nil)
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 0)])
        client.setState(.ready)
        let e = expectation(description: "bulk")
        DispatchQueue.global().async {
            let r = t.getData(VC.STORE.ALL_PARAMS, length: BULK_PARAMS_SIZE)
            XCTAssertEqual(r?.count, Int(BULK_PARAMS_SIZE))
            e.fulfill()
        }
        wait(for: [e], timeout: 3)
        XCTAssertTrue(client.commands.isEmpty, "the snapshot answered; no tunnelled 0xA0")
    }

    func testPairingPromptRunsAndStoresToken() {
        let (t, client, tokens) = make()
        var prompted: String?
        t.pairingPrompt = { request, reply in prompted = request.hubName; reply("123456") }
        t.connect(to: URL(string: "ws://10.0.0.2:11915/dspi/v1")!)
        XCTAssertNil(client.connectCalls.first?.1, "no token yet")
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(prompted, "Studio")
        XCTAssertEqual(client.pairCalls, ["123456"])
        XCTAssertEqual(tokens.token(forHub: "hub-1"), "tok-abc")
        XCTAssertEqual(t.session, 7)
        tokens.removeToken(forHub: "hub-1")
    }

    func testGenerationBumpsPerReadyConnection() {
        let (t, client, _) = make()
        let g0 = t.generation
        client.setState(.ready)
        XCTAssertEqual(t.generation, g0 + 1)
        client.setState(.failed("x")); client.setState(.ready)
        XCTAssertEqual(t.generation, g0 + 2)
    }
    func testMarkDisconnectedFromAWorkerPublishesOfflineAndReconnects() {
        let (t, client, _) = make()
        t.connect(to: URL(string: "ws://10.0.0.2:11915/dspi/v1")!)
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 0)])
        client.setState(.ready)
        XCTAssertTrue(t.isConnected)

        var seen: [Bool] = []
        let sub = t.isConnectedPublisher.dropFirst().sink { seen.append($0) }
        defer { sub.cancel() }

        // The command layer declares the link dead from its poll queue, where
        // a Timer would never fire.
        let offline = expectation(description: "offline")
        DispatchQueue.global().async {
            t.markDisconnected()
            DispatchQueue.main.async { offline.fulfill() }
        }
        wait(for: [offline], timeout: 3)
        XCTAssertEqual(seen.first, false, "the view model needs a false before the next true")
        XCTAssertFalse(t.isConnected)
        XCTAssertEqual(client.disconnectCalls, 1)

        // First backoff step is 1 s; the reconnect must land on this run loop.
        let reconnected = expectation(description: "reconnect")
        reconnected.assertForOverFulfill = false
        let probe = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            if client.connectCalls.count >= 2 { reconnected.fulfill() }
        }
        wait(for: [reconnected], timeout: 3)
        probe.invalidate()
        XCTAssertEqual(client.connectCalls.count, 2)
    }
    func testMainThreadGetFailsAtOnceWithoutAReadySession() {
        let (t, client, _) = make()
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 0)])
        client.setState(.connecting)
        let started = Date()
        let r = t.getControlResult(request: 0x50, value: 0, index: 0, length: 4)
        XCTAssertEqual(r, .failure(.noDevice))
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2)
        XCTAssertTrue(client.commands.isEmpty, "nothing was sent to a hub we are not ready on")
    }

    func testMainThreadGetIsBoundedWhenTheHubStopsAnswering() {
        let (t, client, _) = make()
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 0)])
        client.setState(.ready)
        client.answersCommands = false

        // A poll timer firing during the wait asks again, as the Stats window's
        // 60 ms timer did; that request must return at once, not nest a wait.
        var nestedElapsed: TimeInterval?
        var nestedResult: Result<Data, LinkStatus>?
        let probe = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
            let s = Date()
            nestedResult = t.getControlResult(request: 0x51, value: 0, index: 0, length: 4)
            nestedElapsed = Date().timeIntervalSince(s)
        }

        let started = Date()
        let r = t.getControlResult(request: 0x50, value: 0, index: 0, length: 4)
        let elapsed = Date().timeIntervalSince(started)
        probe.invalidate()

        XCTAssertEqual(r, .failure(.timeout))
        XCTAssertLessThan(elapsed, 1.5, "NetworkTransport.mainThreadWait plus slack")
        XCTAssertEqual(nestedResult, .failure(.timeout))
        XCTAssertLessThan(nestedElapsed ?? 99, 0.1, "a nested main-thread GET does not wait")
        XCTAssertEqual(client.commands.map { $0.bRequest }, [0x50], "the nested GET was not sent")
    }
    func testUnattributedChangesAreNeverTakenForOurOwnEcho() {
        let (t, client, _) = make()
        // A hub that did not tell us our id leaves the session at 0; knob
        // turns and the OS volume slider arrive with origin 0 too.
        client.sessionID = 0
        XCTAssertFalse(t.isOwnWrite(origin: 0))
        XCTAssertFalse(t.isOwnWrite(origin: 4))

        client.sessionID = 7
        XCTAssertTrue(t.isOwnWrite(origin: 7))
        XCTAssertFalse(t.isOwnWrite(origin: 0), "origin 0 is unattributed, not ours")
        XCTAssertFalse(t.isOwnWrite(origin: 4), "another client's write")
    }
    func testAuthDeadlineDuringThePromptDoesNotOpenASecondPrompt() {
        let (t, client, _) = make()
        var prompts = 0
        t.pairingPrompt = { _, reply in
            prompts += 1
            // While the user reads the prompt the hub's 30 s auth deadline
            // closes the socket (4001) and the reconnect asks for a PIN again.
            if prompts == 1 {
                client.setState(.failed("authentication timed out"))
                client.setState(.awaitingAuth(needsPairing: true))
            }
            reply("123456")
        }
        t.connect(to: URL(string: "ws://10.0.0.2:11915/dspi/v1")!)
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(prompts, 1, "one alert, not one per reconnect")
        XCTAssertEqual(client.pairCalls, ["123456"])
    }

    func testPINTypedAfterTheSocketClosedIsSentOnTheNextConnection() {
        let (t, client, _) = make()
        var prompts = 0
        t.pairingPrompt = { _, reply in
            prompts += 1
            client.setState(.failed("authentication timed out"))
            reply("123456")
        }
        t.connect(to: URL(string: "ws://10.0.0.2:11915/dspi/v1")!)
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(client.pairCalls, [], "nothing to pair with yet")

        // The reconnect reaches the hub and asks again: the held PIN answers.
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(client.pairCalls, ["123456"])
    }

    /// The prompt is a window sheet now: it answers later, after the run loop
    /// has moved on.  A reconnect while it is up asks nothing new, and the
    /// late answer goes to whichever connection is waiting for it.
    func testALateAnswerFromTheSheetReachesTheWaitingConnection() {
        let (t, client, _) = make()
        var prompts = 0
        var answer: ((String?) -> Void)?
        t.pairingPrompt = { _, reply in prompts += 1; answer = reply }
        t.connect(to: URL(string: "ws://10.0.0.2:11915/dspi/v1")!)
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(client.pairCalls, [], "nothing sent while the sheet is up")

        client.setState(.failed("authentication timed out"))
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(prompts, 1, "one sheet, not one per reconnect")

        answer?("123456")
        XCTAssertEqual(client.pairCalls, ["123456"])
    }

    @MainActor
    func testPairingRequestsQueueAndEachIsAnsweredOnce() {
        let center = PairingPromptCenter()
        var answers: [String: [String?]] = [:]
        center.present(hubName: "Kitchen") { answers["Kitchen", default: []].append($0) }
        center.present(hubName: "Bridge") { answers["Bridge", default: []].append($0) }
        XCTAssertEqual(center.current?.hubName, "Kitchen", "the first request is shown")

        center.answer("123456")
        center.answer(nil)                  // the sheet's own dismissal afterwards
        XCTAssertEqual(answers["Kitchen"], ["123456"], "answered once")
        XCTAssertNil(answers["Bridge"])

        let next = expectation(description: "next request shown")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { next.fulfill() }
        wait(for: [next], timeout: 2)
        XCTAssertEqual(center.current?.hubName, "Bridge")
        center.answer(nil)
        XCTAssertEqual(answers["Bridge"], [nil])
        XCTAssertNil(center.current)
    }

    func testOnlyDigitsAreKeptInThePIN() {
        XCTAssertEqual(PairingPrompt.sanitize(" 48-29 13x9"), "482913")
        XCTAssertEqual(PairingPrompt.sanitize("١٢٣"), "", "non-ASCII digits are not the hub's")
    }

    func testCancellingPairingThenSelectingTheDeviceAgainReconnects() {
        let (t, client, _) = make()
        t.pairingPrompt = { _, reply in reply(nil) }
        t.connect(to: URL(string: "ws://10.0.0.2:11915/dspi/v1")!)
        t.bind(serial: "AAAA")
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(client.disconnectCalls, 1)
        XCTAssertEqual(client.connectCalls.count, 1)

        t.selectDevice(DSPiDevice(serial: "AAAA", locationID: 0,
                                  hub: RemoteHubRef(hubID: "hub-1", hubName: "Studio", handle: 255),
                                  remoteName: nil))
        XCTAssertEqual(client.connectCalls.count, 2, "selecting again asks for a new connection")
    }

    // MARK: Boards the Console cannot drive

    /// A board without `protocol` is never announced as connected, so the
    /// view model does not read it, fail, drop the socket and reconnect into
    /// the same failure. The user is told why instead.
    func testABoardWithoutProtocolIsNotConnectedAndSaysWhy() {
        let (t, client, _) = make()
        t.bind(serial: "OLD1")
        client.setDevices([LinkDeviceInfo(handle: 0, serial: "OLD1", name: "Old", state: .online)])
        client.setState(.ready)
        XCTAssertFalse(t.isConnected)
        XCTAssertEqual(t.errorMessage?.contains("older than 1.1.7"), true, t.errorMessage ?? "nil")

        client.setDevices([LinkDeviceInfo(handle: 0, serial: "OLD1", name: "Old", state: .online,
                                          protocolVersion: LinkDeviceProtocol(major: 1, minor: 0))])
        XCTAssertTrue(t.isConnected, "updated elsewhere, it connects")
        XCTAssertNil(t.errorMessage, "and the notice goes away")
    }

    /// A hub older than spec 1.3 lists no `protocol` for any board; the
    /// notice names the hub rather than blaming the board.
    func testAnOldHubIsNamedAsTheReason() {
        let (t, client, _) = make()
        client.hubProto = LinkProtoVersion(major: 1, minor: 2)
        t.bind(serial: "AAAA")
        client.setDevices([LinkDeviceInfo(handle: 0, serial: "AAAA", name: "A", state: .online)])
        client.setState(.ready)
        XCTAssertFalse(t.isConnected)
        XCTAssertEqual(t.errorMessage?.hasPrefix("Studio runs an older DSPi Link"), true, t.errorMessage ?? "nil")
    }

    func testANewerProtocolMajorAsksForANewerConsole() {
        let (t, client, _) = make()
        t.bind(serial: "NEW2")
        client.setDevices([LinkDeviceInfo(handle: 0, serial: "NEW2", name: "N", state: .online,
                                          protocolVersion: LinkDeviceProtocol(major: 2, minor: 0))])
        client.setState(.ready)
        XCTAssertFalse(t.isConnected)
        XCTAssertEqual(t.errorMessage?.contains("Update DSPi Console"), true, t.errorMessage ?? "nil")
    }

    // MARK: Close codes (spec 5)

    private let hubURL = URL(string: "ws://10.0.0.2:11915/dspi/v1")!

    private func waitPast(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Spins the main run loop until `condition` holds or `timeout` passes.
    @discardableResult
    private func waitUntil(_ timeout: TimeInterval = 4, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return true
    }

    /// A protocol error (4000) or a normal close (1000) would only repeat:
    /// the transport stays down, and browse news does not redial it.
    func testFinalCloseCodesDoNotReconnect() {
        for code in [4000, 1000] {
            let (t, client, _) = make()
            t.connect(to: hubURL)
            client.setState(.ready)
            client.lastCloseCode = code
            client.setState(.failed("closed"))
            waitPast(2.0)   // well past the first 1 s backoff step
            XCTAssertEqual(client.connectCalls.count, 1, "no reconnect after \(code)")
            t.hubSeen(at: URL(string: "ws://10.0.0.9:11915/dspi/v1")!, reappeared: true)
            XCTAssertEqual(client.connectCalls.count, 1, "nor on a new address")
        }
    }

    func testHubRestartReconnectsWithBackoff() {
        let (t, client, _) = make()
        t.connect(to: hubURL)
        client.setState(.ready)
        client.lastCloseCode = 4003
        client.setState(.failed("hub shutting down"))
        XCTAssertEqual(client.connectCalls.count, 1, "not at once")
        XCTAssertTrue(waitUntil { client.connectCalls.count == 2 }, "after the first 1 s step")
    }

    /// A revoked token (4002) is dropped, and the hub is asked again after a
    /// backoff step, not at once, so a misbehaving hub cannot spin it; with
    /// no token left the hub asks to pair and the prompt shows.
    func testRevokedTokenIsDroppedAndPairingAskedAfterBackoff() {
        let (t, client, tokens) = make()
        tokens.setToken("old-token", forHub: "hub-1")
        var prompted = 0
        t.pairingPrompt = { _, _ in prompted += 1 }
        t.connect(to: hubURL)
        XCTAssertEqual(client.connectCalls.last?.1, "old-token")
        client.setState(.ready)

        client.lastCloseCode = 4002
        client.setState(.failed("access revoked"))
        XCTAssertNil(tokens.token(forHub: "hub-1"), "the revoked token is forgotten")
        XCTAssertEqual(client.connectCalls.count, 1, "not straight back")
        XCTAssertTrue(waitUntil { client.connectCalls.count == 2 }, "back after the backoff step")
        XCTAssertNil(client.connectCalls.last?.1, "with no token to offer")
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(prompted, 1)
    }

    /// A hub the composite picked on its own gives up instead of prompting.
    func testNoPromptWhenTheTransportMayNotAsk() {
        let (t, client, tokens) = make()
        tokens.setToken("old-token", forHub: "hub-1")
        var prompted = 0
        var cancelled = 0
        t.pairingPrompt = { _, _ in prompted += 1 }
        t.mayPromptForPairing = { false }
        t.onPairingCancelled = { cancelled += 1 }
        t.connect(to: hubURL)
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(prompted, 0)
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(client.disconnectCalls, 1)
        XCTAssertNil(tokens.token(forHub: "hub-1"), "a token the hub refused is not kept")
    }

    /// The auth deadline (4001) closing the socket under an open prompt is
    /// not retried on its own; the PIN, when it comes, opens a new session
    /// and is sent there.
    func testAuthDeadlineWaitsForThePromptThenReconnects() {
        let (t, client, _) = make()
        var answer: ((String?) -> Void)?
        t.pairingPrompt = { _, reply in answer = reply }
        t.connect(to: hubURL)
        client.setState(.awaitingAuth(needsPairing: true))
        client.lastCloseCode = 4001
        client.setState(.failed("authentication timed out"))
        waitPast(2.0)
        XCTAssertEqual(client.connectCalls.count, 1, "no reconnect loop while the user types")

        answer?("123456")
        XCTAssertEqual(client.connectCalls.count, 2, "the PIN opens a new session")
        client.lastCloseCode = nil
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(client.pairCalls, ["123456"])
    }

    /// A session that wanted a PIN, with nobody to type one, stops on 4001.
    func testAuthDeadlineWaitingForAPINWithNoPromptStops() {
        let (t, client, _) = make()
        t.connect(to: hubURL)
        client.setState(.awaitingAuth(needsPairing: true))   // no prompt installed
        client.lastCloseCode = 4001
        client.setState(.failed("authentication timed out"))
        waitPast(2.0)
        XCTAssertEqual(client.connectCalls.count, 1)
    }

    /// 4001 on a session that offered a token is not about a PIN (a bridge
    /// closes an address's oldest unauthenticated session when a third
    /// opens): retried with backoff, not given up.
    func testAuthDeadlineAfterOfferingATokenReconnects() {
        let (t, client, tokens) = make()
        tokens.setToken("tok", forHub: "hub-1")
        t.connect(to: hubURL)
        client.lastCloseCode = 4001
        client.setState(.failed("authentication timed out"))
        XCTAssertTrue(waitUntil { client.connectCalls.count == 2 }, "the session comes back")
        XCTAssertEqual(client.connectCalls.last?.1, "tok")
    }

    /// A PIN held for the next connection, when that connection also ends in
    /// 4001 before asking, redials at once rather than hang.
    func testAuthDeadlineWithAPendingPINRedials() {
        let (t, client, _) = make()
        var answer: ((String?) -> Void)?
        t.pairingPrompt = { _, reply in answer = reply }
        t.connect(to: hubURL)
        client.setState(.awaitingAuth(needsPairing: true))
        client.setState(.failed("connection lost"))        // reconnect booked
        answer?("123456")                                   // held for it
        XCTAssertEqual(client.pairCalls, [])
        XCTAssertTrue(waitUntil { client.connectCalls.count == 2 })
        client.lastCloseCode = 4001
        client.setState(.failed("authentication timed out"))
        XCTAssertEqual(client.connectCalls.count, 3, "redialled at once for the held PIN")
        client.lastCloseCode = nil
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(client.pairCalls, ["123456"])
    }

    // MARK: Pairing words and token keys (spec 6.2)

    func testThePromptIsToldWhereThePINComesFrom() {
        let (t, client, _) = make()
        var request: LinkPairingRequest?
        t.pairingPrompt = { r, _ in request = r }
        client.pinSource = .fixed
        t.connect(to: hubURL)
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(request, LinkPairingRequest(hubName: "Studio", pinSource: .fixed))
    }

    func testPromptWordingFollowsThePINSource() {
        let window = PairingPrompt.instructions("Studio", pinSource: .window)
        let fixed = PairingPrompt.instructions("Bridge", pinSource: .fixed)
        XCTAssertTrue(window.contains("shown on Studio"), window)
        XCTAssertTrue(window.contains("Allow a New Client"), window)
        XCTAssertFalse(fixed.contains("Allow a New Client"), "a bridge has no such setting")
        XCTAssertFalse(fixed.contains("shown"), "nothing is shown on a fixed-PIN hub")
        XCTAssertTrue(fixed.contains("PIN of Bridge"), fixed)
    }

    /// A browsed hub's token goes only to a hello naming that hub (any case).
    func testATokenIsOfferedOnlyToTheHubItBelongsTo() {
        let (t, client, tokens) = make()
        tokens.setToken("mine", forHub: "hub-1")
        client.hubInfo = LinkHubInfo(id: "HUB-1", name: "Studio", kind: .console)
        t.connect(to: hubURL)
        XCTAssertEqual(client.connectCalls.last?.1, "mine")

        client.hubInfo = LinkHubInfo(id: "someone-else", name: "Other", kind: .bridge)
        t.connect(to: hubURL)
        XCTAssertNil(client.connectCalls.last?.1)
    }

    /// Hub ids are public in TXT records.  A host whose hello claims another
    /// hub's id gets nothing, even though a token is stored under that id.
    func testAHelloClaimingAnotherHubsIdGetsNoToken() {
        let (t, client, tokens) = make()
        tokens.setToken("mine", forHub: "hub-1")
        tokens.setToken("victim-secret", forHub: "victim-hub")
        client.hubInfo = LinkHubInfo(id: "victim-hub", name: "Rogue", kind: .console)
        t.connect(to: hubURL)
        XCTAssertNil(client.connectCalls.last?.1)
    }

    /// A typed address whose info endpoint never answered keeps a stand-in
    /// id; its token lives there, with the id of the hub that issued it, and
    /// is never offered to a hello naming another hub.
    func testAStandInTokenGoesOnlyToTheHubThatIssuedIt() {
        let client = LinkClientFake()
        let tokens = LinkTokenStore(service: "test-\(UUID().uuidString)")
        let standIn = "manual:10.0.0.2:11915"
        let t = NetworkTransport(client: client, hubID: standIn, hubName: "10.0.0.2",
                                 tokens: tokens, clientName: "Tester")
        t.pairingPrompt = { _, reply in reply("123456") }
        client.hubInfo = LinkHubInfo(id: "8c1f-real", name: "Studio", kind: .console)
        t.connect(to: hubURL)
        client.setState(.awaitingAuth(needsPairing: true))
        XCTAssertEqual(tokens.token(forHub: standIn), "tok-abc")
        XCTAssertNil(tokens.token(forHub: "8c1f-real"), "not filed under an id a hello merely claimed")

        t.connect(to: hubURL)
        XCTAssertEqual(client.connectCalls.last?.1, "tok-abc", "the issuing hub gets it back")

        tokens.setToken("victim-secret", forHub: "victim-hub")
        client.hubInfo = LinkHubInfo(id: "victim-hub", name: "Rogue", kind: .console)
        t.connect(to: hubURL)
        XCTAssertNil(client.connectCalls.last?.1, "neither its own token nor the other hub's")
    }

    /// A stand-in token an earlier build stored, without the issuer record,
    /// still goes to the typed address; revoking it clears both records.
    func testALegacyStandInTokenIsOfferedAndCleanedUp() {
        let client = LinkClientFake()
        let tokens = LinkTokenStore(service: "test-\(UUID().uuidString)")
        let standIn = "manual:10.0.0.2:11915"
        tokens.setToken("legacy", forHub: standIn)
        let t = NetworkTransport(client: client, hubID: standIn, hubName: "10.0.0.2",
                                 tokens: tokens, clientName: "Tester")
        client.hubInfo = LinkHubInfo(id: "8c1f-real", name: "Studio", kind: .console)
        t.connect(to: hubURL)
        XCTAssertEqual(client.connectCalls.last?.1, "legacy")
        client.setState(.ready)
        client.lastCloseCode = 4002
        client.setState(.failed("access revoked"))
        XCTAssertNil(tokens.token(forHub: standIn))
        XCTAssertNil(tokens.token(forHub: standIn + "#hid"))
    }

    // MARK: Lock refusals (spec 7.7)

    func testAViewersRefusedLockSaysItCannotMakeChanges() {
        let (t, client, _) = make()
        client.capabilities = ["cmd", "lock"]
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 0)])
        client.setState(.ready)

        client.lockResult = .failure(.rejected(code: LinkErrorCode.denied, message: "viewer"))
        XCTAssertFalse(offMain { t.acquireDeviceLock(reason: "Saving preset", timeout: 5) })
        XCTAssertEqual(DeviceLock.refusalMessage, DeviceLock.deniedMessage)
        XCTAssertNotEqual(DeviceLock.deniedMessage, DeviceLock.lockedMessage)

        client.lockResult = .failure(.rejected(code: LinkErrorCode.locked, message: nil))
        XCTAssertFalse(offMain { t.acquireDeviceLock(reason: "Saving preset", timeout: 5) })
        XCTAssertEqual(DeviceLock.refusalMessage, DeviceLock.lockedMessage)
        XCTAssertEqual(presetFailureText(PRESET_STATUS_LOCKED), DeviceLock.lockedMessage)
    }

    /// Every attempt sets its own reason, so an alert never repeats an older
    /// refusal from another hub.
    func testALockRefusalNeverCarriesAStaleReason() {
        let (viewer, viewerClient, _) = make()
        viewerClient.capabilities = ["cmd", "lock"]
        viewer.bind(serial: "AAAA")
        viewerClient.setDevices([info("AAAA", handle: 0)])
        viewerClient.setState(.ready)
        viewerClient.lockResult = .failure(.rejected(code: LinkErrorCode.denied, message: nil))
        XCTAssertFalse(offMain { viewer.acquireDeviceLock(reason: "x", timeout: 5) })
        XCTAssertEqual(DeviceLock.refusalMessage, DeviceLock.deniedMessage)

        let (unbound, unboundClient, _) = make()
        unboundClient.capabilities = ["cmd", "lock"]
        XCTAssertFalse(offMain { unbound.acquireDeviceLock(reason: "x", timeout: 5) })
        XCTAssertEqual(DeviceLock.refusalMessage, DeviceLock.notConnectedMessage)
    }

    private func offMain<T>(_ body: @escaping () -> T) -> T {
        let e = expectation(description: "off main")
        var out: T?
        DispatchQueue.global().async { out = body(); e.fulfill() }
        wait(for: [e], timeout: 10)
        return out!
    }

    /// The protocol notice does not wipe an unrelated error already shown.
    func testProtocolNoticeLeavesOtherErrorsAlone() {
        let (t, client, _) = make()
        t.bind(serial: "AAAA")
        client.setDevices([info("AAAA", handle: 0)])
        client.setState(.failed("connection lost"))
        XCTAssertEqual(t.errorMessage, "connection lost")
        client.setDevices([info("AAAA", handle: 0)])
        XCTAssertEqual(t.errorMessage, "connection lost")
    }
}
